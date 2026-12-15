"""Experimental board-to-PC RF framing; distinct from PC-to-board replay.

This reference implementation proves transport behaviour, not FPGA continuity.
"""

from dataclasses import dataclass
import struct
import zlib

MAGIC = b'EGRC\r\n\x1a\n'
VERSION = 1
START, DATA, END = 1, 2, 3
HARDWARE, SYNTHETIC = 1, 2
MAX_SAMPLES = 262_144
HEADER = struct.Struct('!8sHHIQQQIIIIQQII')
UINT64_MAX = (1 << 64) - 1


class CaptureError(ValueError):
    """A stream cannot be certified complete; retain only as a failed capture."""


@dataclass(frozen=True)
class Frame:
    kind: int
    flags: int
    session: int
    sequence: int
    first: int
    rate: int
    samples: int = 0
    payload: bytes = b''
    dropped: int = 0
    overruns: int = 0


def encode(frame, *, payload_crc32=zlib.crc32):
    """Encode a frame, including fault counters for negative tests/reporting."""
    fields = (MAGIC, VERSION, frame.kind, frame.flags, frame.session,
              frame.sequence, frame.first, frame.rate, frame.samples,
              len(frame.payload), payload_crc32(frame.payload), frame.dropped,
              frame.overruns, 0, 0)
    header = HEADER.pack(*fields)
    return header[:-4] + struct.pack('!I', zlib.crc32(header[:-4])) + frame.payload


def exact(connection, size):
    data = bytearray()
    while len(data) < size:
        block = connection.recv(size - len(data))
        if not block:
            raise CaptureError('truncated stream before explicit END')
        data.extend(block)
    return bytes(data)


def read_frame(connection):
    header = exact(connection, HEADER.size)
    (magic, version, kind, flags, session, sequence, first, rate, samples,
     length, crc, dropped, overruns, reserved, header_crc) = HEADER.unpack(header)
    if zlib.crc32(header[:-4]) != header_crc:
        raise CaptureError('header checksum mismatch')
    if magic != MAGIC or version != VERSION or reserved:
        raise CaptureError('unsupported framing')
    if kind not in (START, DATA, END) or flags not in (HARDWARE, SYNTHETIC):
        raise CaptureError('unsupported kind or provenance')
    if not session or rate != 40_000_000:
        raise CaptureError('invalid session or unsupported sample rate')
    if kind == DATA:
        if not 0 < samples <= MAX_SAMPLES or samples % 4:
            raise CaptureError('invalid data sample count')
        if length != samples * 5 // 4 or first > UINT64_MAX - samples:
            raise CaptureError('invalid data extent')
    elif samples or length or crc:
        raise CaptureError('control frame contains sample data')
    if dropped or overruns:
        raise CaptureError(f'source loss: dropped={dropped}, overruns={overruns}')
    payload = exact(connection, length)
    if zlib.crc32(payload) != crc:
        raise CaptureError('payload checksum mismatch')
    return Frame(kind, flags, session, sequence, first, rate, samples, payload,
                 dropped, overruns)


def receive(connection, sink, *, expected_provenance=HARDWARE):
    """Write only validated blocks. Caller owns timeout and partial-file policy.

    Requires sender half-close after END. TCP EOF without END is always failure.
    Hardware provenance is a sender declaration, not independent proof of origin.
    """
    start = read_frame(connection)
    if start.kind != START or start.sequence != 0:
        raise CaptureError('expected START with sequence zero')
    if start.flags != expected_provenance:
        raise CaptureError('unexpected provenance')
    sequence, first, total, blocks = 1, start.first, 0, 0
    while True:
        frame = read_frame(connection)
        if (frame.session, frame.flags, frame.rate) != (
                start.session, start.flags, start.rate):
            raise CaptureError('session properties changed')
        if frame.sequence != sequence or frame.first != first:
            raise CaptureError('sequence or sample discontinuity')
        if frame.kind == END:
            if connection.recv(1):
                raise CaptureError('bytes after END')
            return dict(status='COMPLETE', provenance=(
                'synthetic' if start.flags == SYNTHETIC else 'hardware-declared'),
                session=start.session, first_sample=start.first, samples=total,
                blocks=blocks, sample_rate=start.rate)
        if frame.kind != DATA:
            raise CaptureError('unexpected START during capture')
        written = sink.write(frame.payload)
        if written != len(frame.payload):
            raise CaptureError('short sink write')
        first += frame.samples
        total += frame.samples
        blocks += 1
        sequence += 1


def pack_samples(values):
    """Reference LDS packing; intentionally not a production 40-Msps packer."""
    if len(values) % 4 or any(not 0 <= x <= 1023 for x in values):
        raise ValueError('expected groups of four unsigned 10-bit samples')
    out = bytearray()
    for i in range(0, len(values), 4):
        a, b, c, d = values[i:i + 4]
        out.extend(((a << 30) | (b << 20) | (c << 10) | d).to_bytes(5, 'big'))
    return bytes(out)
