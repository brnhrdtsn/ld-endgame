"""Offline native-field bob/weave experiment. Not production RTL or a quality claim."""
from dataclasses import dataclass
import numpy as np


@dataclass
class Field:
    rgb: np.ndarray
    valid: np.ndarray
    parity: int
    timestamp: int
    epoch: int = 0


def bob(field):
    rgb = field.rgb
    height, width, _ = rgb.shape
    out = np.empty((2 * height, width, 3), np.uint8)
    for y in range(height * 2):
        a = b = y // 2
        if y % 2 != field.parity:
            if field.parity and y:
                a -= 1
            elif not field.parity and y != height * 2 - 1:
                b += 1
        good = ((field.valid[a] & 2) != 0) & ((field.valid[b] & 2) != 0)
        out[y] = np.where(good[:, None], ((rgb[a].astype(np.uint16) + rgb[b].astype(np.uint16) + 1) // 2), 0).astype(np.uint8)
    return out


class AdaptiveBob:
    """4 field rows x 8 pixels, 3 stable observations, immediate motion exit.

    Default same-parity RGB max-channel differences: mean <=6 and peak <=32.
    Optional 2x2 rounded averaging applies ONLY to motion detection.
    Invalid history/motion is dilated one block in every direction.
    Known limitation: two-field-periodic motion can alias this detector.
    """
    def __init__(self, detector_cell=1, mean_limit=6, peak_limit=32, comb_veto=False):
        assert detector_cell in (1, 2)
        self.cell = detector_cell
        self.mean_limit, self.peak_limit = mean_limit, peak_limit
        self.comb_veto = comb_veto
        self.history = []
        self.confidence = None

    def push(self, field):
        h, w, channels = field.rgb.shape
        assert channels == 3 and h % 4 == 0 and w % 8 == 0
        assert field.parity in (0, 1) and field.valid.shape == (h, w)
        shape = (h // 4, w // 8)
        linked = bool(self.history) and (
            self.history[-1].epoch == field.epoch
            and self.history[-1].parity != field.parity
            and 600000 <= field.timestamp - self.history[-1].timestamp <= 735000
            and self.history[-1].rgb.shape == field.rgb.shape)
        if not linked:
            self.history = []
            self.confidence = np.zeros(shape, np.uint8)
        output = bob(field)
        mask = np.zeros((h, w), bool)
        if len(self.history) == 2:
            old, opposite = self.history
            assert old.parity == field.parity
            def detector(rgb):
                if self.cell == 1:
                    return rgb.astype(np.int16)
                return ((rgb.astype(np.uint16).reshape(h//2,2,w//2,2,3).sum(axis=(1,3))+2)//4).astype(np.int16)
            delta = np.max(np.abs(detector(field.rgb) - detector(old.rgb)), axis=2)
            blocks = delta.reshape(shape[0], 4//self.cell, shape[1], 8//self.cell)
            valid = ((field.valid == 3) & (old.valid == 3) & (opposite.valid == 3))
            valid = valid.reshape(shape[0], 4, shape[1], 8).all(axis=(1, 3))
            stable = (blocks.sum(axis=(1, 3)) <= (32//self.cell**2) * self.mean_limit) & (blocks.max(axis=(1, 3)) <= self.peak_limit) & valid
            padded = np.pad(~stable, 1, constant_values=True)
            unsafe = np.zeros(shape, bool)
            for y in range(3):
                for x in range(3):
                    unsafe |= padded[y:y + shape[0], x:x + shape[1]]
            self.confidence = np.where(unsafe, 0, np.minimum(self.confidence + 1, 3)).astype(np.uint8)
            mask = np.repeat(np.repeat(self.confidence == 3, 4, axis=0), 8, axis=1)
            if self.comb_veto:
                # Candidate missing rows bracketed by current-field samples.
                # A single outlier could be real fine horizontal detail. Reject
                # only same-direction excursions persisting for >=3 field rows.
                r = np.arange(h)
                a = np.maximum(r - field.parity, 0)
                b = np.minimum(r + 1 - field.parity, h - 1)
                lower = np.minimum(field.rgb[a], field.rgb[b]).astype(np.int16)
                upper = np.maximum(field.rgb[a], field.rgb[b]).astype(np.int16)
                candidate = opposite.rgb.astype(np.int16)
                veto = np.zeros((h, w), bool)
                for excursions in ((candidate > upper + 32).any(axis=2),
                                   (candidate < lower - 32).any(axis=2)):
                    run = excursions[:-2] & excursions[1:-1] & excursions[2:]
                    for offset in range(3):
                        veto[offset:offset + h - 2] |= run
                # One field-row/pixel halo also covers the endpoint of a comb
                # run, where a current-field transition can mask the excursion.
                halo = np.pad(veto, 1, mode='edge')
                veto = np.zeros((h,w), bool)
                for y in range(3):
                    for x in range(3):
                        veto |= halo[y:y+h,x:x+w]
                mask &= ~veto
            missing = output[1 - field.parity::2]
            missing[mask] = opposite.rgb[mask]
        self.history = (self.history + [field])[-2:]
        # Original field rows must never be changed by deinterlacing.
        native = np.where(((field.valid & 2) != 0)[..., None], field.rgb, 0)
        assert np.array_equal(output[field.parity::2], native)
        return output, mask
