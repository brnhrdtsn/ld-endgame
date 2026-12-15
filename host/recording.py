"""Strict LDRF v1 reference receiver. Run on simulation output, not a network socket."""
import argparse
from dataclasses import dataclass, field
import json
from pathlib import Path
import struct
import zlib

MAGIC = 0x4C44524600010000
HEADER = struct.Struct('<6Q')
MAX_SAMPLES = 512


class RecordingError(ValueError):
    pass


@dataclass
class Session:
    session_id: int
    samples: list = field(default_factory=list)
    gaps: list = field(default_factory=list)
    total_seen: int = 0
    total_dropped: int = 0
    next_index: int = 0
    next_sequence: int = 0


def parse_recording(blob: bytes) -> list[Session]:
    """Validate all records before returning any session as complete.

    Small-capture reference implementation; holds data in memory. A production
    receiver needs streaming transactional files and a bounded receive queue.
    """
    offset = 0
    sessions = []
    known_ids = set()
    active = None
    while offset < len(blob):
        begin = offset
        if len(blob)-offset < HEADER.size:
            raise RecordingError('truncated header')
        tag, sid, seq, index, count, flags = HEADER.unpack_from(blob, offset)
        offset += HEADER.size
        kind = tag & 0xffff
        if tag & ~0xffff != MAGIC or kind not in (1, 2):
            raise RecordingError('unknown magic/version/record type')
        if flags:
            raise RecordingError('unsupported flags or invalid capture counters')
        if kind == 1 and not 1 <= count <= MAX_SAMPLES:
            raise RecordingError('invalid sample count')
        payload_bytes = ((count+3)//4)*8 if kind == 1 else 0
        if len(blob)-offset < payload_bytes+8:
            raise RecordingError('truncated payload/trailer')
        payload = blob[offset:offset+payload_bytes]
        offset += payload_bytes
        trailer, = struct.unpack_from('<Q', blob, offset)
        if trailer != zlib.crc32(blob[begin:offset]):
            raise RecordingError('CRC mismatch or nonzero trailer reserved bits')
        offset += 8
        if active is None:
            if sid in known_ids or seq != 0:
                raise RecordingError('reused session ID or missing first frame')
            active = Session(sid)
            known_ids.add(sid)
        if sid != active.session_id or seq != active.next_sequence:
            raise RecordingError('unexpected session or frame sequence')
        active.next_sequence += 1
        if index < active.next_index:
            raise RecordingError('overlapping/reordered sample range')
        if index > active.next_index:
            active.gaps.append((active.next_index, index-active.next_index))
        if kind == 1:
            if index+count > (1 << 64)-1:
                raise RecordingError('sample index overflow')
            values = struct.unpack('<'+'H'*(payload_bytes//2), payload)
            if any(value > 1023 for value in values[:count]) or any(values[count:]):
                raise RecordingError('invalid 10-bit value or nonzero payload padding')
            active.samples.extend((index+i, value) for i, value in enumerate(values[:count]))
            active.next_index = index+count
        else:
            if count != sum(length for _, length in active.gaps):
                raise RecordingError('end loss total disagrees with index gaps')
            if len(active.samples)+count != index:
                raise RecordingError('end sample total fails conservation')
            active.total_seen, active.total_dropped = index, count
            sessions.append(active)
            active = None
    if active is not None:
        raise RecordingError('incomplete session: missing END record')
    if not sessions:
        raise RecordingError('no complete sessions')
    return sessions


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('capture', type=Path)
    parser.add_argument('--output-dir', type=Path, required=True)
    args = parser.parse_args()
    sessions = parse_recording(args.capture.read_bytes())
    args.output_dir.mkdir(parents=True, exist_ok=True)
    # Received samples only; never conceal gaps by manufacturing zero samples.
    for session in sessions:
        stem = args.output_dir / f'session_{session.session_id}'
        metadata = {'session_id': session.session_id, 'sample_encoding': 'unsigned-10-in-u16le',
                    'stored_samples': len(session.samples), 'total_seen': session.total_seen,
                    'total_dropped': session.total_dropped, 'gaps': session.gaps,
                    'complete': True, 'lossless': session.total_dropped == 0}
        with stem.with_suffix('.u16le').open('xb') as out:
            for _, value in session.samples:
                out.write(struct.pack('<H', value))
        with stem.with_suffix('.json').open('x', encoding='utf-8') as out:
            json.dump(metadata, out, indent=2)
    print(f'Validated and wrote {len(sessions)} session(s)')


if __name__ == '__main__':
    main()
