"""Offline NTSC burst lock and fractional line-phase alignment experiment.

Acquires an arbitrary phase reference independently in each observed field.
This is relative line alignment, not absolute hue or colour-frame recovery.
"""
from dataclasses import dataclass
import numpy as np
from decoder.ntsc_tbc import interpolate

FSC = 315e6 / 88
ANGLE = np.arange(910) * np.pi / 2
WINDOW = (np.arange(910) / (4 * FSC) > 5.8e-6) & (np.arange(910) / (4 * FSC) < 7.3e-6)
DESIGN = np.column_stack((np.sin(ANGLE[WINDOW]), np.cos(ANGLE[WINDOW]), np.ones(WINDOW.sum())))


def wrap(angle):
    return np.angle(np.exp(1j * angle))


def measure(row, valid):
    """Fit sin/cos/DC over the central burst; reject any missing support."""
    row, valid = np.asarray(row), np.asarray(valid, dtype=bool)
    if row.shape != (910,) or valid.shape != row.shape:
        raise ValueError('expected one 910-sample line')
    if not np.all(valid[WINDOW]) or not np.all(np.isfinite(row[WINDOW])):
        return None
    coefficients = np.linalg.lstsq(DESIGN, row[WINDOW], rcond=None)[0]
    amplitude = float(np.hypot(*coefficients[:2]))
    residual = float(np.sqrt(np.mean((row[WINDOW] - DESIGN @ coefficients)**2)))
    return dict(phase=float(np.arctan2(coefficients[1], coefficients[0])),
                amplitude=amplitude, residual=residual,
                usable=amplitude >= 8 and residual <= amplitude * .25)


class Lock:
    """Three-line acquisition, 45-degree jump gate, two-line holdover.

    Input phases have the nominal adjacent-line pi alternation removed.
    The reference freezes after acquisition; phase jumps explicitly reacquire.
    """
    def __init__(self):
        self.reference = None
        self.pending = []
        self.last = 0.
        self.missing = 0

    def update(self, phase):
        if phase is None:
            self.pending = []
            self.missing += 1
            if self.reference is not None and self.missing <= 2:
                return self.last, 'holdover'
            self.reference = None
            return 0., 'unlocked'
        if not np.isfinite(phase):
            raise ValueError('nonfinite phase')
        self.missing = 0
        if self.reference is not None and abs(wrap(phase - self.reference)) > np.pi/4:
            self.reference, self.pending = None, []
        if self.reference is None:
            if self.pending and abs(wrap(phase - self.pending[-1])) > np.pi/4:
                self.pending = []
            self.pending.append(phase)
            if len(self.pending) < 3:
                return 0., 'acquiring'
            self.reference = float(np.angle(np.mean(np.exp(1j*np.array(self.pending)))))
            self.pending = []
        self.last = float(wrap(self.reference - phase))
        return self.last, 'measured'


@dataclass
class Aligned:
    ire: np.ndarray
    valid: np.ndarray
    source_position: np.ndarray
    status: np.ndarray
    phase_adjustment: np.ndarray
    amplitude: np.ndarray


def align(values, valid, corrected, *, start_sample=0):
    """Resample original input once using burst-adjusted source coordinates.

    Preserve sync-only pixels on acquisition/loss; status is mandatory for
    consumers. Invalid TBC rows reset lock and are never filled in. A constant
    shift per line cannot correct within-line time-base distortion.
    """
    output = corrected.ire.copy()
    masks = corrected.valid.copy()
    positions = corrected.source_position.copy()
    shape = corrected.row_good.shape
    status = np.full(shape, 'invalid_row', dtype='U16')
    adjustment = np.zeros(shape)
    amplitude = np.full(shape, np.nan)
    for f in range(shape[0]):
        lock = Lock()
        for row in range(shape[1]):
            if not corrected.row_good[f, row]:
                lock = Lock()
                continue
            burst = measure(corrected.ire[f, row], corrected.valid[f, row])
            if burst is not None:
                amplitude[f, row] = burst['amplitude']
            phase = wrap(burst['phase'] - row*np.pi) if burst and burst['usable'] else None
            delta, state = lock.update(phase)
            status[f, row] = state
            adjustment[f, row] = delta
            if state in ('measured', 'holdover'):
                # radians -> output pixels -> local input samples
                step = (corrected.line_end[f, row] - corrected.line_start[f, row]) / 910
                positions[f, row] += delta / (np.pi/2) * step
                output[f, row], masks[f, row] = interpolate(values, valid, positions[f, row] - start_sample)
                if not masks[f, row].all():
                    status[f, row] = 'invalid_support'
    return Aligned(output, masks, positions, status, adjustment, amplitude)
