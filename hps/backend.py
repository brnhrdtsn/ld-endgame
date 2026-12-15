"""Driver-facing buffer ownership contract and deterministic file-replay backend.

Replay is flow-controlled and does not model a running ADC, interrupts or caches.
There is intentionally no /dev/mem or guessed Linux ioctl implementation here.
"""
from collections import deque
from dataclasses import dataclass
from typing import Protocol


class CaptureError(RuntimeError):
    pass


@dataclass(frozen=True)
class Completion:
    slot: int
    token: int
    words: int
    error: int = 0


@dataclass(frozen=True)
class Done:
    # Queued buffers cancelled by the driver after the final hardware drain.
    cancelled: tuple[int, ...]


class Backend(Protocol):
    slot_count: int
    capacity: int  # Bytes per slot; fixed, divisible by 32.

    def submit(self, slot: int, token: int) -> None: ...
    def start(self, session_id: int) -> None: ...
    def stop(self) -> None: ...
    def poll(self, timeout: float) -> Completion | Done | None: ...
    def data(self, completion: Completion) -> memoryview: ...
    def release(self, completion: Completion) -> None: ...
    def abort(self) -> None: ...


class ReplayBackend:
    """One finite LDRF session through fixed buffers and one held completion.

    The source is borrowed. STOP drains the remaining fixture, not a newly
    generated ADC END. Abort quarantines submitted buffers; it never fakes DONE.
    """
    def __init__(self, source, slot_count=8, capacity=1024*1024):
        if not 2 <= slot_count <= 64 or not 32 <= capacity <= 4*1024*1024 or capacity % 32:
            raise ValueError('use 2..64 slots of 32-byte-aligned size, 32 bytes..4 MiB')
        self.slot_count, self.capacity = slot_count, capacity
        self.source = source
        self.buffers = [bytearray(capacity) for _ in range(slot_count)]
        self.states = ['free'] * slot_count
        self.pending = deque()
        self.held = None
        self.started = self.eof = self.done = self.aborted = self.stop_requested = False

    def submit(self, slot, token):
        if self.aborted or self.done or not 0 <= slot < self.slot_count or self.states[slot] != 'free':
            raise CaptureError('slot is not free for submission')
        if not 1 <= token <= 0xffffffff:
            raise CaptureError('invalid descriptor token')
        self.states[slot] = 'device'
        self.pending.append((slot, token))

    def start(self, session_id):
        if self.started or self.aborted or not 0 <= session_id < 1 << 64:
            raise CaptureError('backend cannot start')
        self.started = True

    def stop(self):
        self.stop_requested = True

    def poll(self, timeout):
        if not self.started or self.aborted:
            raise CaptureError('backend is not running')
        if self.held is not None:
            return self.held
        if self.eof:
            cancelled = tuple(slot for slot, _ in self.pending)
            for slot in cancelled:
                self.states[slot] = 'free'
            self.pending.clear()
            self.done = True
            return Done(cancelled)
        if not self.pending:
            return None
        slot, token = self.pending.popleft()
        used = 0
        while used < self.capacity:
            chunk = self.source.read(self.capacity-used)
            if not chunk:
                self.eof = True
                break
            if len(chunk) > self.capacity-used:
                raise CaptureError('source exceeded requested read size')
            self.buffers[slot][used:used+len(chunk)] = chunk
            used += len(chunk)
        if used % 8:
            raise CaptureError('truncated DMA word')
        self.states[slot] = 'complete'
        self.held = Completion(slot, token, used//8)
        return self.held

    def data(self, completion):
        if self.held is not completion or self.states[completion.slot] != 'complete':
            raise CaptureError('buffer is not owned by the consumer')
        return memoryview(self.buffers[completion.slot])[:completion.words*8].toreadonly()

    def release(self, completion):
        if self.held is not completion:
            raise CaptureError('stale or duplicate completion acknowledgement')
        self.states[completion.slot] = 'free'
        self.held = None

    def abort(self):
        self.stop_requested = self.aborted = True
        self.states = ['quarantined' if state != 'free' else state for state in self.states]
