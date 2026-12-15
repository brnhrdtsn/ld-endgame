"""Experimental causal integer RF power gate; not enabled in FPGA/default decode.

No RF gain or phase arithmetic changes. Threshold is frozen within each block.
Only fully supported blocks with >=75% above-threshold samples train the level.
Rejected blocks hold the reference indefinitely, preventing a long dropout from
teaching the detector to accept its residual carrier. Reset starts acquisition.
"""
import numpy as np


class RelativePowerGate:
    BLOCK = 1024
    FLOOR = 6028210 // 4  # provisional: equivalent power floor to 2x RF gain

    def __init__(self):
        self.reset()

    def reset(self):
        self.reference = self.count = self.total = self.accepted = 0
        self.supported = True

    @property
    def threshold(self):
        return max(self.FLOOR, self.reference >> 4)

    def __call__(self, power, support):
        power, support = np.asarray(power), np.asarray(support, bool)
        if power.ndim != 1 or support.shape != power.shape:
            raise ValueError('power/support shape')
        if np.any(power < 0) or np.any(power >= 1 << 37) or np.any(power != np.floor(power)):
            raise ValueError('37-bit unsigned power required')
        result = np.empty(len(power), bool)
        pos = 0
        while pos < len(power):
            n = min(self.BLOCK-self.count, len(power)-pos)
            p, s = power[pos:pos+n], support[pos:pos+n]
            ok = s & (p >= self.threshold)
            result[pos:pos+n] = ok
            self.total += int(p.sum())
            self.accepted += int(ok.sum())
            self.supported &= bool(s.all())
            self.count += n
            pos += n
            if self.count == self.BLOCK:
                if self.supported and self.accepted >= 768:
                    mean = self.total >> 10
                    # Fast acquisition/upward tracking; slow qualified release.
                    self.reference = mean if mean >= self.reference else self.reference-((self.reference-mean+255) >> 8)
                self.count = self.total = self.accepted = 0
                self.supported = True
        return result
