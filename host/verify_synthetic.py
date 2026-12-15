"""Check a committed PC recording against the FPGA's free-running 10-bit ramp.

Transport CRC/END are checked by tcp_recording before it commits the directory.
This independently checks persisted samples, packing, gaps, tail and totals.
"""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import sys


def require(condition, message):
    if not condition:
        raise ValueError(message)


def integer(value):
    return type(value) is int and 0 <= value < 1 << 64


def gaps_from(file):
    while line := file.readline(257):
        require(len(line) <= 256, 'oversized gap record')
        gap = json.loads(line)
        require(isinstance(gap, dict) and set(gap) == {'start', 'count'}
                and integer(gap['start']) and integer(gap['count'])
                and gap['count'] > 0, 'invalid gap record')
        yield gap['start'], gap['count']


def samples_from(file, encoding, digest):
    group = 5 if encoding == 'lds' else 2
    while chunk := file.read(group * 4096):
        digest.update(chunk)
        require(len(chunk) % group == 0, 'truncated raw sample group')
        if encoding == 'lds':
            for pos in range(0, len(chunk), 5):
                a, b, c, d, e = chunk[pos:pos+5]
                yield a*4 + b//64
                yield (b % 64)*16 + c//16
                yield (c % 16)*64 + d//4
                yield (d % 4)*256 + e
        else:
            for (sample,) in struct.iter_unpack('<h', chunk):
                require(sample % 64 == 0, 's16 sample has nonzero padding bits')
                yield sample//64 + 512


def verify(directory, *, minimum_samples=1024, expected_phase=None):
    directory = Path(directory)
    require(integer(minimum_samples) and minimum_samples > 0, 'invalid minimum sample count')
    require(expected_phase is None or type(expected_phase) is int and 0 <= expected_phase < 1024,
            'phase must be 0..1023')
    require(directory.suffix in ('.complete', '.lossy'), 'recording is not committed')
    with (directory/'metadata.json').open('rb') as file:
        metadata = json.loads(file.read(16385))
        require(file.tell() <= 16384, 'oversized metadata')
    require(isinstance(metadata, dict), 'invalid metadata')
    for field in ('session_id', 'received_samples', 'file_samples', 'tail_samples',
                  'total_seen', 'total_dropped'):
        require(integer(metadata.get(field)), f'invalid {field}')
    sid = metadata['session_id']
    lost = metadata['total_dropped']
    require(directory.name == f'session_{sid}.' + ('lossy' if lost else 'complete'),
            'directory name disagrees with session/loss totals')
    require(metadata.get('complete') is True and metadata.get('lossless') is (lost == 0),
            'invalid completion/loss status')
    require(metadata.get('gaps_file') == 'gaps.jsonl', 'unexpected gap filename')
    encoding = metadata.get('encoding')
    require(encoding in ('lds', 's16'), 'unsupported encoding')
    tail_count = metadata['tail_samples']
    require(tail_count < 4 and (encoding == 'lds' or tail_count == 0), 'invalid tail count')
    require(metadata['received_samples'] == metadata['file_samples'] + tail_count
            and metadata['total_seen'] == metadata['received_samples'] + lost,
            'metadata totals disagree')
    digest = hashlib.sha256()
    phase = expected_phase
    index = stored = dropped = 0
    with (directory/'gaps.jsonl').open(encoding='utf-8') as gap_file:
        gaps = gaps_from(gap_file)
        gap = next(gaps, None)

        def advance_gaps():
            nonlocal gap, index, dropped
            while gap is not None and gap[0] == index:
                index += gap[1]
                dropped += gap[1]
                require(index <= metadata['total_seen'], 'gap exceeds END total')
                gap = next(gaps, None)
            require(gap is None or gap[0] > index, 'overlapping or unsorted gaps')

        def check(sample):
            nonlocal phase, index, stored
            advance_gaps()
            require(index < metadata['total_seen'], 'samples exceed END total')
            if phase is None:
                phase = (sample - index) % 1024
            require(sample == (index + phase) % 1024, f'ramp mismatch at sample index {index}')
            stored += 1
            index += 1

        with (directory/f'capture.{encoding}').open('rb') as file:
            for sample in samples_from(file, encoding, digest):
                check(sample)
        require(stored == metadata['file_samples'], 'raw file sample count disagrees')
        tail_path = directory/'tail.u16le'
        tail = b''
        if tail_count:
            with tail_path.open('rb') as file:
                tail = file.read(7)
        require(bool(tail_count) or not tail_path.exists(), 'unexpected tail file')
        require(len(tail) == tail_count*2, 'tail size disagrees')
        for (sample,) in struct.iter_unpack('<H', tail):
            require(sample < 1024, 'invalid tail sample')
            check(sample)
        advance_gaps()
        require(gap is None and index == metadata['total_seen'] and dropped == lost,
                'gap/sample accounting disagrees')
    require(stored == metadata['received_samples'] and stored >= minimum_samples,
            'insufficient samples or received count disagrees')
    return dict(session_id=sid, encoding=encoding, samples=stored, dropped=dropped,
                phase=phase, lossless=lost == 0, raw_sha256=digest.hexdigest(),
                tail_sha256=hashlib.sha256(tail).hexdigest())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--minimum-samples', type=int, default=1024)
    parser.add_argument('--expected-phase', type=int)
    args = parser.parse_args()
    try:
        result = verify(args.directory, minimum_samples=args.minimum_samples,
                        expected_phase=args.expected_phase)
        print(json.dumps(result, indent=2))
        return 0 if result['lossless'] else 2
    except (OSError, ValueError, TypeError) as error:
        print(f'Synthetic recording verification failed: {error}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
