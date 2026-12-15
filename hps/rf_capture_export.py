"""Reference DMA-recording to Ethernet adapter, not a live HPS capture service.

The caller supplies only B-fenced DMA bytes and atomic source-provenance snapshots.
Python packing is for qualification, not a sustained 40-Msps implementation.
"""
import struct
import zlib

from host.recording import HEADER as DMA_HEADER, MAGIC as DMA_MAGIC, MAX_SAMPLES as DMA_MAX
from host.rf_capture_wire import (
    CaptureError, Frame, START, DATA, END, HARDWARE, MAX_SAMPLES,
    UINT64_MAX, encode, pack_samples,
)


def read_exact(source, size):
    data = bytearray()
    while len(data) < size:
        block = source.read(size - len(data))
        if not block:
            raise CaptureError('DMA recording truncated')
        data.extend(block)
    return bytes(data)


def export_recording(source, connection, snapshot, *, provenance=HARDWARE):
    """Send one recording, rejecting any loss; caller half-closes on success.

    snapshot(final=False/True) is an integration contract, not a hardware API.
    final=True must wait for completion of every write and stable final status.
    Failed calls must close the connection without END and retain failure status.
    """
    initial = snapshot(final=False)

    def check_status(status, final=False):
        if (not status['origin_valid'] or status['index_fault'] or status['dma_fault']
                or (final and not status['quiesced'])):
            raise CaptureError('source provenance or DMA completion failure')
        if (status['session'], status['origin']) != (
                initial['session'], initial['origin']):
            raise CaptureError('source session changed')

    check_status(initial)
    sid, origin = initial['session'], initial['origin']
    if not 0 < sid <= UINT64_MAX or not 0 <= origin <= UINT64_MAX:
        raise CaptureError('invalid origin/session')
    connection.sendall(encode(Frame(START, provenance, sid, 0, origin, 40_000_000)))
    relative, dma_sequence, sequence, sent = 0, 0, 1, 0
    pending = []

    def emit(values):
        nonlocal sequence, sent
        if origin + sent + len(values) > UINT64_MAX:
            raise CaptureError('absolute index overflow')
        connection.sendall(encode(Frame(DATA, provenance, sid, sequence,
            origin + sent, 40_000_000, len(values), pack_samples(values))))
        sequence += 1
        sent += len(values)

    while True:
        header = read_exact(source, DMA_HEADER.size)
        tag, record_sid, seq, index, count, flags = DMA_HEADER.unpack(header)
        kind = tag & 0xffff
        if tag & ~0xffff != DMA_MAGIC or kind not in (1, 2) or flags:
            raise CaptureError('invalid DMA record header')
        if record_sid != sid or seq != dma_sequence or index != relative:
            raise CaptureError('DMA session/sequence/sample discontinuity')
        if kind == 1 and not 1 <= count <= DMA_MAX:
            raise CaptureError('invalid DMA record length')
        length = ((count + 3) // 4) * 8 if kind == 1 else 0
        body = read_exact(source, length)
        trailer, = struct.unpack('<Q', read_exact(source, 8))
        if trailer != zlib.crc32(body, zlib.crc32(header)):
            raise CaptureError('DMA record CRC mismatch')
        if kind == 2:
            if count:
                raise CaptureError('DMA end reports sample loss')
            if source.read(1):
                raise CaptureError('trailing DMA recording bytes')
            check_status(snapshot(final=True), final=True)
            if len(pending) % 4:
                raise CaptureError('stop not aligned to four samples; no padding permitted')
            if pending:
                emit(pending)
            connection.sendall(encode(Frame(END, provenance, sid, sequence,
                origin + sent, 40_000_000)))
            return dict(samples=sent, session=sid, origin=origin)
        values = struct.unpack('<' + 'H' * (length // 2), body)
        if any(v > 1023 for v in values[:count]) or any(values[count:]):
            raise CaptureError('invalid DMA sample/padding')
        if relative + count > UINT64_MAX:
            raise CaptureError('relative sample overflow')
        pending.extend(values[:count])
        while len(pending) >= MAX_SAMPLES:
            emit(pending[:MAX_SAMPLES])
            del pending[:MAX_SAMPLES]
        relative += count
        dma_sequence += 1
