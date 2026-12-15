"""Bounded capture orchestration; driver-owned buffers -> unchanged LDRF -> sink."""
import math
import struct
import time
import zlib
from dataclasses import dataclass

from host.recording import HEADER, MAGIC, MAX_SAMPLES
from .backend import Backend, CaptureError, Completion, Done


class FrameGate:
    """Validate framing/CRC/accounting; retain END until driver confirms drain.

    Buffers at most one 1080-byte frame. Sample values/padding and recording
    persistence are independently validated by the existing PC receiver.
    """
    def __init__(self, session_id, send):
        self.session_id, self.send = session_id, send
        self.pending = bytearray()
        self.target = HEADER.size
        self.sequence = self.next_index = self.stored = self.lost = 0
        self.end = None

    def feed(self, data):
        view = memoryview(data)
        while view:
            if self.end is not None:
                raise CaptureError('data after END')
            take = min(self.target-len(self.pending), len(view))
            self.pending.extend(view[:take])
            view = view[take:]
            if len(self.pending) != self.target:
                continue
            tag, sid, seq, index, count, flags = HEADER.unpack_from(self.pending)
            kind = tag & 0xffff
            if self.target == HEADER.size:
                if tag & ~0xffff != MAGIC or kind not in (1, 2) or flags or sid != self.session_id:
                    raise CaptureError('invalid LDRF header/session')
                if kind == 1 and not 1 <= count <= MAX_SAMPLES:
                    raise CaptureError('invalid sample count')
                self.target += (((count+3)//4)*8 if kind == 1 else 0) + 8
                continue
            if struct.unpack_from('<Q', self.pending, self.target-8)[0] != zlib.crc32(self.pending[:-8]):
                raise CaptureError('invalid LDRF CRC/trailer')
            if seq != self.sequence or index < self.next_index:
                raise CaptureError('unexpected sequence/sample index')
            self.sequence += 1
            self.lost += index-self.next_index
            if kind == 1:
                if index+count >= 1 << 64:
                    raise CaptureError('sample index overflow')
                self.stored += count
                self.next_index = index+count
                self.send(bytes(self.pending))
            else:
                if count != self.lost or self.stored+self.lost != index:
                    raise CaptureError('END totals disagree')
                self.end = bytes(self.pending)
            self.pending.clear()
            self.target = HEADER.size

    def finish(self):
        if self.pending or self.end is None:
            raise CaptureError('DMA completed without a complete END record')
        self.send(self.end)


@dataclass(frozen=True)
class Result:
    session_id: int
    bytes_sent: int
    buffers: int
    samples: int
    dropped: int


def capture(backend: Backend, send, session_id: int, *, timeout=5.0,
            stop_requested=lambda: False, clock=time.monotonic, duration=None):
    """Single capture, synchronous all-or-error sink, fixed driver buffer pool.

    `send` must consume all bytes before returning, without retaining a DMA view.
    Backend poll and sink writes must have finite timeouts. On failure, outstanding
    buffers remain the backend's responsibility until coordinated quiescence.
    Optional duration requests STOP using elapsed monotonic time after START;
    it is a software deadline (bounded by callbacks), not a sample-count limit.
    """
    if not 0 <= session_id < 1 << 64 or not math.isfinite(timeout) or timeout <= 0:
        raise ValueError('invalid session ID or timeout')
    if duration is not None and (not math.isfinite(duration) or duration <= 0):
        raise ValueError('duration must be finite and positive')
    if not 2 <= backend.slot_count <= 64 or not 32 <= backend.capacity <= 4*1024*1024 or backend.capacity % 32:
        raise ValueError('invalid backend buffer geometry')
    owned = {}
    next_token = 1
    sent = completed = 0
    def counted_send(data):
        nonlocal sent
        send(data)
        sent += len(data)
    gate = FrameGate(session_id, counted_send)
    def queue(slot):
        nonlocal next_token
        if next_token > 0xffffffff:
            raise CaptureError('descriptor token exhausted; start a new capture')
        backend.submit(slot, next_token)
        owned[slot] = next_token
        next_token += 1
    try:
        for slot in range(backend.slot_count):
            queue(slot)
        backend.start(session_id)
        progress = clock()
        deadline = None if duration is None else progress + duration
        stopped = False
        stop_time = None
        while True:
            if not stopped and (stop_requested() or (deadline is not None and clock() >= deadline)):
                backend.stop()
                stopped = True
                stop_time = clock()
            remaining = timeout-(clock()-progress)
            if stop_time is not None:
                remaining = min(remaining, timeout-(clock()-stop_time))
            if remaining <= 0:
                raise CaptureError('DMA completion timeout')
            poll_time = min(0.1, remaining)
            if deadline is not None and not stopped:
                poll_time = min(poll_time, max(0, deadline-clock()))
            event = backend.poll(poll_time)
            if event is None:
                continue
            if isinstance(event, Done):
                if len(set(event.cancelled)) != len(event.cancelled) or set(event.cancelled) != set(owned):
                    raise CaptureError('driver DONE did not return every outstanding buffer')
                owned.clear()
                gate.finish()
                return Result(session_id, sent, completed, gate.stored, gate.lost)
            if not isinstance(event, Completion):
                raise CaptureError('unknown driver event')
            if owned.get(event.slot) != event.token or event.error or not 0 <= event.words <= backend.capacity//8:
                raise CaptureError('invalid, stale or failed DMA completion')
            if event.words == 0 and gate.end is None:
                raise CaptureError('empty completion before END')
            data = backend.data(event)
            if len(data) != event.words*8:
                raise CaptureError('DMA mapping length differs from completion')
            gate.feed(data)
            del data
            backend.release(event)
            del owned[event.slot]
            completed += 1
            progress = clock()
            if gate.end is None:
                queue(event.slot)
    except BaseException as error:
        try:
            backend.abort()
        except Exception as abort_error:
            error.add_note(f'Backend abort also failed: {abort_error}')
        raise
