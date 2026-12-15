"""Bounded LDRF receiver; writes Domesday-compatible .lds or .s16 files."""
import argparse
import json
import os
from pathlib import Path
import struct
import sys
import zlib

if __package__:
    from .recording import HEADER, MAGIC, MAX_SAMPLES, RecordingError
else:
    from recording import HEADER, MAGIC, MAX_SAMPLES, RecordingError


def read_exact(source, size, allow_eof=False):
    first = source.read(size)
    if len(first) == size:
        return first
    if not first and allow_eof:
        return None
    data = bytearray(first)
    while len(data) < size:
        chunk = source.read(size - len(data))
        if not chunk:
            if not data and allow_eof:
                return None
            raise RecordingError('truncated record / disconnected input')
        data.extend(chunk)
    return data


def records(source, codec=None):
    """At most one 1080-byte frame in memory; short reads are normal."""
    while (header := read_exact(source, HEADER.size, True)) is not None:
        tag, sid, seq, index, count, flags = HEADER.unpack(header)
        kind = tag & 0xffff
        if tag & ~0xffff != MAGIC or kind not in (1, 2) or flags:
            raise RecordingError('invalid tag/version/type/flags')
        if kind == 1 and not 1 <= count <= MAX_SAMPLES:
            raise RecordingError('invalid sample count')
        size = ((count + 3) // 4) * 8 if kind == 1 else 0
        body = read_exact(source, size + 8)
        if struct.unpack_from('<Q', body, size)[0] != zlib.crc32(body[:size], zlib.crc32(header)):
            raise RecordingError('CRC mismatch or reserved trailer bits')
        if codec is not None:
            values = codec.convert(bytes(body[:size]), count) if kind == 1 else b''
            yield kind, sid, seq, index, count, values
            continue
        values = struct.unpack('<' + 'H' * (size // 2), body[:size])
        if kind == 1 and (any(v > 1023 for v in values[:count]) or any(values[count:])):
            raise RecordingError('invalid sample value/padding')
        yield kind, sid, seq, index, count, values[:count]


def pack_lds(values):
    """Four unsigned 10-bit samples, MSB first, in five bytes."""
    out = bytearray()
    for i in range(0, len(values), 4):
        a, b, c, d = values[i:i+4]
        out.extend(((a << 30) | (b << 20) | (c << 10) | d).to_bytes(5, 'big'))
    return out


def durable_close(file):
    file.flush()
    os.fsync(file.fileno())
    file.close()


def record(source, output, encoding='lds', backend='auto'):
    """Synchronous backpressure with a fixed 1 MiB buffered output file.

    A session directory stays .partial until END, all file flushes and metadata
    succeed. No RAM list of sessions, samples, or gaps grows with capture length.
    Directory reservations on disk reject reused IDs without an in-memory set.
    """
    if encoding not in ('lds', 's16'):
        raise ValueError('unsupported output encoding')
    if backend not in ('auto', 'python', 'native'):
        raise ValueError('unsupported backend')
    codec = None
    if backend != 'python':
        from native_codec import LIBRARY, NativeCodec
        if backend == 'native' or LIBRARY.exists():
            codec = NativeCodec(encoding)
    output = Path(output)
    output.mkdir(parents=True, exist_ok=True)
    active = None
    handles = []
    completed = 0
    try:
        for kind, sid, seq, index, count, values in records(source, codec):
            if active is None:
                if seq != 0:
                    raise RecordingError('missing first frame')
                base = output / f'session_{sid}'
                # Persistent exclusive reservation also prevents overwrite after failure.
                with base.with_suffix('.reserved').open('x'):
                    pass
                partial = base.with_suffix('.partial')
                partial.mkdir()
                raw = (partial / f'capture.{encoding}').open('xb', buffering=1024*1024)
                handles.append(raw)
                gaps = (partial / 'gaps.jsonl').open('x', encoding='utf-8')
                handles.append(gaps)
                active = sid
                sequence = next_index = stored = lost = 0
                pending = ()
            if sid != active or seq != sequence or index < next_index:
                raise RecordingError('unexpected session/sequence/sample index')
            sequence += 1
            if index > next_index:
                gap = index - next_index
                gaps.write(json.dumps({'start': next_index, 'count': gap}) + '\n')
                lost += gap
            if kind == 1:
                if index + count > (1 << 64) - 1:
                    raise RecordingError('sample index overflow')
                if codec is not None:
                    raw.write(values)
                elif encoding == 's16':
                    raw.write(struct.pack('<' + 'h' * count, *((v - 512) * 64 for v in values)))
                else:
                    combined = pending + values
                    end = len(combined) // 4 * 4
                    raw.write(pack_lds(combined[:end]))
                    pending = combined[end:]
                stored += count
                next_index = index + count
            else:
                if count != lost or stored + lost != index:
                    raise RecordingError('END totals disagree with samples/gaps')
                if codec is not None:
                    pending = codec.tail()
                # LDS cannot represent a partial group: preserve the final 1..3
                # samples separately, without adding fictional RF samples.
                if pending:
                    with (partial / 'tail.u16le').open('xb') as tail:
                        tail.write(struct.pack('<' + 'H' * len(pending), *pending))
                        tail.flush()
                        os.fsync(tail.fileno())
                durable_close(raw)
                durable_close(gaps)
                metadata = dict(session_id=sid, sample_rate_hz=40_000_000,
                    sample_rate_source='configured assumption; LDRF v1 has no rate field',
                    encoding=encoding, received_samples=stored, file_samples=stored-len(pending),
                    tail_samples=len(pending), total_seen=index, total_dropped=lost,
                    complete=True, lossless=lost == 0, gaps_file='gaps.jsonl')
                with (partial / 'metadata.json').open('x', encoding='utf-8') as meta:
                    json.dump(metadata, meta, indent=2)
                    meta.flush()
                    os.fsync(meta.fileno())
                # Directory rename is the commit marker, not metadata alone.
                partial.rename(base.with_suffix('.lossy' if lost else '.complete'))
                handles.clear()
                if codec is not None:
                    codec.reset()
                active = None
                completed += 1
        if active is not None or not completed:
            raise RecordingError('incomplete stream: no END / no complete session')
        return completed
    finally:
        for handle in handles:
            if not handle.closed:
                handle.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('capture', help='LDRF file, or - for binary stdin')
    parser.add_argument('--output-dir', type=Path, required=True)
    parser.add_argument('--format', choices=('lds', 's16'), default='lds')
    parser.add_argument('--backend', choices=('auto', 'python', 'native'), default='auto')
    args = parser.parse_args()
    try:
        if args.capture == '-':
            total = record(sys.stdin.buffer, args.output_dir, args.format, args.backend)
        else:
            with open(args.capture, 'rb') as source:
                total = record(source, args.output_dir, args.format, args.backend)
        print(f'Completed {total} session(s); inspect metadata and .lossy directories.')
    except (OSError, RecordingError, KeyboardInterrupt) as error:
        print(f'Recording failed: {error}. Uncommitted sessions remain .partial.', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
