"""Separate Y/C offline fork of frozen RGB baseline. Not production RTL or a quality claim."""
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


class AdaptiveYCBob:
    """Frozen-baseline fork: separate integer Y and R-Y/B-Y motion checks.

    2x2 detection, 4x8 blocks, three stable observations; Y mean/peak 8/32,
    chroma 24/96. Full-resolution Y >32 adds a local one-pixel rejection halo.
    Existing RGB comb veto and provenance rules remain unchanged.
    """
    def __init__(self, detector_cell=2, mean_limit=8, peak_limit=32, comb_veto=True):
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
            def yc(rgb):
                rgb = rgb.astype(np.int32)
                y = (77*rgb[...,0] + 150*rgb[...,1] + 29*rgb[...,2] + 128) >> 8
                return y, np.stack((rgb[...,0]-y, rgb[...,2]-y), axis=2)
            current_y, current_c = yc(detector(field.rgb))
            old_y, old_c = yc(detector(old.rgb))
            dy = np.abs(current_y-old_y)
            dc = np.max(np.abs(current_c-old_c), axis=2)
            def block_stable(delta, mean, peak):
                blocks = delta.reshape(shape[0], 4//self.cell, shape[1], 8//self.cell)
                return (blocks.sum(axis=(1,3)) <= (32//self.cell**2)*mean) & (blocks.max(axis=(1,3)) <= peak)
            valid = ((field.valid == 3) & (old.valid == 3) & (opposite.valid == 3))
            valid = valid.reshape(shape[0], 4, shape[1], 8).all(axis=(1,3))
            stable = block_stable(dy, self.mean_limit, self.peak_limit) & block_stable(dc, 24, 96) & valid
            padded = np.pad(~stable, 1, constant_values=True)
            unsafe = np.zeros(shape, bool)
            for y in range(3):
                for x in range(3):
                    unsafe |= padded[y:y + shape[0], x:x + shape[1]]
            self.confidence = np.where(unsafe, 0, np.minimum(self.confidence + 1, 3)).astype(np.uint8)
            mask = np.repeat(np.repeat(self.confidence == 3, 4, axis=0), 8, axis=1)
            # Full-resolution luminance exit catches narrow moving edges.
            # One-pixel halo; no extra field history.
            local = np.abs(yc(field.rgb)[0]-yc(old.rgb)[0]) > 32
            halo = np.pad(local, 1, mode='edge')
            for yy in range(3):
                for xx in range(3):
                    mask &= ~halo[yy:yy+h,xx:xx+w]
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
