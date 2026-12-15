"""Finite-file CSR/memory model for software tests; no AXI timing or ADC pacing."""
from .backend import CaptureError
from . import registers as r


class CsrReplayDevice:
    def __init__(self, source, slots=8, capacity=1024*1024):
        if not 2 <= slots <= 64 or not 32 <= capacity <= 4*1024*1024 or capacity % 32:
            raise ValueError('invalid simulated DMA geometry')
        self.source = source
        self.buffers = tuple(r.DmaBuffer(0x100000+n*capacity, capacity) for n in range(slots))
        self.memory = [bytearray(capacity) for _ in self.buffers]
        self.regs = {}
        self.pending = self.completion = None
        self.active = self.done = self.eof = self.fault = self.csr_error = self.stopped = False
        self.error = 0
        self.hold = False

    def read32(self, offset):
        if offset == r.STATUS:
            return ((r.ACTIVE if self.active else 0) | (r.PENDING if self.pending else 0) |
                    (r.COMPLETE if self.completion else 0) | (r.SESSION_DONE if self.done else 0) |
                    (r.FAULT if self.fault else 0) | (r.CSR_ERROR if self.csr_error else 0) |
                    (r.CAN_START if not self.active and not self.completion and not self.fault else 0))
        if offset in (r.COMPLETE_TAG, r.COMPLETE_WORDS, r.COMPLETE_ERROR):
            return self.completion[(offset-r.COMPLETE_TAG)//4] if self.completion else 0
        return self.regs.get(offset, 0)

    def write32(self, offset, value):
        if offset != r.ACTION:
            self.regs[offset] = value
            return
        if value == r.START and not self.active and not self.fault:
            self.active = True
            self.done = False
        elif value == r.SUBMIT and self.pending is None:
            self.pending = (self.regs[r.ADDRESS], self.regs[r.WORDS], self.regs[r.TAG])
        elif value == r.ACK and self.completion is not None:
            self.completion = None
            if self.eof and not self.fault:
                self.active = False
                self.done = True
        elif value == r.CANCEL and not self.active:
            self.pending = None
        elif value == r.ACK_DONE and self.done:
            self.done = False
        elif value == r.STOP:
            self.stopped = True  # The finite fixture already contains its END.
        else:
            self.csr_error = True

    def wait(self, timeout):
        if self.hold or not self.active or self.completion or not self.pending or self.fault:
            return
        address, words, token = self.pending
        self.pending = None
        slot = next((n for n, b in enumerate(self.buffers) if b.address == address), None)
        if slot is None or words*8 > self.buffers[slot].capacity:
            raise CaptureError('software submitted an invalid simulated DMA mapping')
        used = 0
        while used < words*8:
            chunk = self.source.read(words*8-used)
            if not chunk:
                self.eof = True
                break
            self.memory[slot][used:used+len(chunk)] = chunk
            used += len(chunk)
        if used % 8:
            raise CaptureError('fixture ends mid-word')
        self.fault = bool(self.error)
        self.completion = (token, 0 if self.error else used//8, self.error)

    def sync_for_device(self, slot):
        pass  # Simulation only. Real driver must supply DMA API synchronization.

    def sync_for_cpu(self, slot):
        pass

    def view(self, slot):
        return memoryview(self.memory[slot])
