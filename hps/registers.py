"""Executable CSR scheduling/ownership reference for the future Linux driver.

The injected IO provider owns DMA allocation, mappings, barriers and IRQ waiting.
This module never maps physical addresses or assumes userspace memory is DMA-safe.
"""
from collections import deque
from dataclasses import dataclass

from .backend import CaptureError, Completion, Done

ACTION, ADDRESS, WORDS, TAG, SID_LO, SID_HI = 0, 4, 8, 12, 16, 20
STATUS, COMPLETE_TAG, COMPLETE_WORDS, COMPLETE_ERROR = 24, 28, 32, 36
START, STOP, SUBMIT, ACK, CANCEL, ACK_DONE = 1, 2, 4, 8, 16, 64
ACTIVE, PENDING, COMPLETE, FAULT, SESSION_DONE, CSR_ERROR, CAN_START = (1 << i for i in range(7))


@dataclass(frozen=True)
class DmaBuffer:
    address: int  # DMA API bus address, supplied by the IO provider.
    capacity: int


class RegisterBackend:
    def __init__(self, io, buffers):
        self.io, self.buffers = io, tuple(buffers)
        self.slot_count = len(self.buffers)
        self.capacity = self.buffers[0].capacity if self.buffers else 0
        if not 2 <= self.slot_count <= 64 or not 32 <= self.capacity <= 4*1024*1024 or self.capacity % 32:
            raise ValueError('invalid DMA pool geometry')
        ranges = []
        for buffer in self.buffers:
            if buffer.capacity != self.capacity or buffer.address % 32 or not 0 <= buffer.address <= (1 << 32)-self.capacity:
                raise ValueError('invalid DMA mapping/alignment/address range')
            ranges.append((buffer.address, buffer.address+self.capacity))
        ranges.sort()
        if any(a[1] > b[0] for a, b in zip(ranges, ranges[1:])):
            raise ValueError('overlapping DMA buffers')
        self.states = ['free']*self.slot_count
        self.queued = deque()
        self.inflight = {}
        self.held = None
        self.started = self.done = self.aborted = False

    def submit(self, slot, token):
        if self.done or self.aborted or not 0 <= slot < self.slot_count or self.states[slot] != 'free':
            raise CaptureError('DMA slot not free')
        if not 1 <= token <= 0xffffffff or token in self.inflight or any(t == token for _, t in self.queued):
            raise CaptureError('invalid or duplicate DMA tag')
        self.states[slot] = 'queued'
        self.queued.append((slot, token))

    def _pump(self, status):
        if self.queued and not status & (PENDING | FAULT | CSR_ERROR | SESSION_DONE):
            slot, token = self.queued.popleft()
            self.states[slot] = 'device'
            self.inflight[token] = slot
            self.io.sync_for_device(slot)
            self.io.write32(ADDRESS, self.buffers[slot].address)
            self.io.write32(WORDS, self.capacity//8)
            self.io.write32(TAG, token)
            self.io.write32(ACTION, SUBMIT)

    def start(self, session_id):
        status = self.io.read32(STATUS)
        if self.started or self.aborted or not status & CAN_START or status & (FAULT | CSR_ERROR | SESSION_DONE):
            raise CaptureError('hardware is not ready for a new capture')
        self.io.write32(SID_LO, session_id & 0xffffffff)
        self.io.write32(SID_HI, session_id >> 32)
        self._pump(status)
        self.started = True  # A failed START write still requires abort/quiescence.
        self.io.write32(ACTION, START)

    def stop(self):
        self.io.write32(ACTION, STOP)

    def poll(self, timeout):
        if not self.started or self.aborted or self.done:
            raise CaptureError('register backend is not running')
        if self.held is not None:
            return self.held
        status = self.io.read32(STATUS)
        if status & COMPLETE:
            token = self.io.read32(COMPLETE_TAG)
            if token not in self.inflight:
                raise CaptureError('hardware returned an unknown DMA tag')
            slot = self.inflight[token]
            self.held = Completion(slot, token, self.io.read32(COMPLETE_WORDS),
                                   self.io.read32(COMPLETE_ERROR))
            self.states[slot] = 'complete'
            return self.held
        if status & (FAULT | CSR_ERROR):
            raise CaptureError(f'hardware fault status 0x{status:08x}')
        if status & SESSION_DONE:
            if status & ACTIVE:
                raise CaptureError('inconsistent hardware DONE/ACTIVE status')
            cancelled = tuple(self.inflight.values())+tuple(slot for slot, _ in self.queued)
            # The hardware is drained, idle and has no completion. Only now can
            # its one speculative pending descriptor be returned without DMA.
            if status & PENDING:
                self.io.write32(ACTION, CANCEL)
            self.io.write32(ACTION, ACK_DONE)
            for slot in cancelled:
                self.states[slot] = 'free'
            self.inflight.clear()
            self.queued.clear()
            self.done = True
            return Done(cancelled)
        self._pump(status)
        self.io.wait(timeout)
        return None

    def data(self, event):
        if event is not self.held or event.error or not 0 <= event.words <= self.capacity//8:
            raise CaptureError('invalid DMA data ownership')
        self.io.sync_for_cpu(event.slot)
        return self.io.view(event.slot)[:event.words*8].toreadonly()

    def release(self, event):
        if event is not self.held or event.error:
            raise CaptureError('invalid completion release')
        self.io.write32(ACTION, ACK)
        del self.inflight[event.token]
        self.states[event.slot] = 'free'
        self.held = None

    def abort(self):
        self.aborted = True
        self.states = ['quarantined' if state != 'free' else state for state in self.states]
        # STOP is a drain request, not cancellation. Never ACK/free/reset merely
        # because software gave up waiting. IO provider retains the mappings.
        if self.started:
            self.io.write32(ACTION, STOP)
