"""RFS1 backend for host.rf_stream.receive; an exclusive qualified IO is required.

IO supplies ordered read32/write32 plus native write_lds(payload). This module
does not map hardware or accept the incompatible RFP1 device. No silent retry.
"""
import time


def prepare_epoch(io, timeout=2.0):
    """Explicitly rearm a finished/failed epoch; caller must have stopped uploads."""
    status = io.read32(4)
    if status & 0x177 == 0 and status & 8:
        return False
    if io.read32(48) != 0x52535431:
        raise RuntimeError('image does not support playback restart')
    if not status & 64 or not status & (16 | 6):
        raise RuntimeError('cannot restart an active playback')
    io.write32(24, 4)
    deadline = time.monotonic()+timeout
    while True:
        status = io.read32(4)
        if status & 0x177 == 0 and status & 8:
            return True
        if time.monotonic() >= deadline:
            raise TimeoutError('playback restart blocked; preserve diagnostics, do not force reset')
        time.sleep(0.001)


class StreamBackend:
    def __init__(self, io, first_sample, bank_samples=2_080_000, timeout=2.0):
        if (type(first_sample) is not int or first_sample < 0 or first_sample % 16
                or type(bank_samples) is not int or not 0 < bank_samples <= 2_080_000
                or bank_samples % 16 or timeout <= 0):
            raise ValueError('invalid stream geometry or timeout')
        self.io, self.first, self.bank_samples, self.timeout = io, first_sample, bank_samples, timeout
        self.sequence, self.sample = 0, first_sample
        self.pending = None
        self.started = self.closed = self.failed = False
        self.metrics = dict(upload_seconds=0.0, max_upload_seconds=0.0,
                            credit_wait_seconds=0.0, seal_wait_seconds=0.0, chunks=0)
        if (io.read32(0) != 0x52465331 or io.read32(28)*16 != bank_samples
                or (io.read32(32) | io.read32(36) << 32) != first_sample):
            raise ValueError('RFS1 identity/geometry mismatch')
        status = self._status()
        if status & 0x71 or not status & 8:
            raise RuntimeError('RFS1 is not an unused ready epoch')

    def _status(self):
        status = self.io.read32(4)
        if status & 6 or self.failed:
            raise RuntimeError('stream fault/quarantine; end this playback before requesting recovery')
        return status

    def _wait(self, mask, value):
        deadline = time.monotonic() + self.timeout
        while True:
            status = self._status()
            if status & mask == value:
                return status
            if time.monotonic() >= deadline:
                raise TimeoutError('RFS1 timeout; do not retry this epoch')
            time.sleep(0.0001)

    def acquire(self, sequence, first, samples, last):
        if (self.pending is not None or self.closed or sequence != self.sequence
                or first != self.sample or not 0 < samples <= self.bank_samples
                or samples % 16 or (not last and samples != self.bank_samples)
                or first+samples >= 1 << 64):
            raise ValueError('invalid chunk order/extent')
        start = time.monotonic()
        self._wait(0x81, 0x80)
        self.metrics['credit_wait_seconds'] += time.monotonic()-start
        # Synchronized bank credit, for this exclusive producer only. Hardware
        # still gates descriptor acceptance; software cannot overwrite a reader.
        self.pending = (sequence, first, samples, bool(last))
        return sequence & 1

    def seal(self, bank, sequence, first, samples, last, payload):
        if (self.pending != (sequence, first, samples, bool(last)) or bank != sequence & 1
                or len(payload) != samples//4*5):
            raise ValueError('chunk does not match acquisition')
        for offset, value in ((8, sequence & 0xffffffff), (12, sequence >> 32),
                              (16, samples//16), (20, int(last))):
            self.io.write32(offset, value)
        self.io.write32(24, 1)
        start = time.monotonic()
        try:
            self.io.write_lds(payload)
        finally:
            elapsed = time.monotonic()-start
            self.metrics['upload_seconds'] += elapsed
            self.metrics['max_upload_seconds'] = max(self.metrics['max_upload_seconds'], elapsed)
        start = time.monotonic()
        self._wait(1, 0)
        self.metrics['seal_wait_seconds'] += time.monotonic()-start
        acknowledged = self.io.read32(40) | self.io.read32(44) << 32
        if acknowledged != sequence:
            raise RuntimeError('memory seal sequence mismatch')
        self.sequence += 1
        self.metrics['chunks'] += 1
        self.sample += samples
        self.pending = None
        self.closed = bool(last)
        if not self.started and (self.sequence == 2 or last):
            self.io.write32(24, 2)
            self._wait(32, 32)
            self.started = True

    def finish(self):
        if not self.closed or self.pending is not None or not self.started:
            raise RuntimeError('completion requested without sealed EOF')
        self._wait(16, 16)  # actual sample delivery, not final memory read

    def abort(self):
        if not self.failed:
            self.failed = True
            self.io.write32(24, 3)
