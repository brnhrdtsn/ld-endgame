"""Causal first-order video deemphasis reference and matching fixture emphasis.

Transfer H(s)=(1+s*t_zero)/(1+s*t_pole), unity DC gain. Corner prewarping
follows the pinned ld-decode convention; coefficients derived independently.
"""
import numpy as np
from scipy import signal

TIME_CONSTANTS = {'NTSC': (120e-9, 320e-9), 'PAL': (100e-9, 400e-9)}


def coefficients(system, sample_rate=40_000_000.0, *, inverse=False):
    if system not in TIME_CONSTANTS:
        raise ValueError('system must be NTSC or PAL')
    if not np.isfinite(sample_rate) or sample_rate <= 0:
        raise ValueError('invalid sample rate')
    zero, pole = TIME_CONSTANTS[system]
    if min(zero, pole) * sample_rate <= 1 / np.pi:
        raise ValueError('filter corner exceeds Nyquist')
    wz = 2 * sample_rate * np.tan(1 / (2 * sample_rate * zero))
    wp = 2 * sample_rate * np.tan(1 / (2 * sample_rate * pole))
    k = 2 * sample_rate
    b = np.array([(1 + k / wz), (1 - k / wz)]) / (1 + k / wp)
    a = np.array([1.0, (1 - k / wp) / (1 + k / wp)])
    if inverse:
        return a / b[0], b / b[0]
    return b, a


def apply(values, *, system, valid=None, sample_rate=40_000_000.0):
    """Filter contiguous valid runs, reset at gaps and mask settling afterward.

    No timestamps are shifted to hide phase delay. Settling threshold is 1e-6
    of the reset-state transient, not an absolute signal-error guarantee.
    """
    values = np.asarray(values, dtype=float)
    if values.ndim != 1:
        raise ValueError('expected one-dimensional video')
    if valid is None:
        valid = np.isfinite(values)
    else:
        valid = np.asarray(valid, dtype=bool)
        if valid.shape != values.shape:
            raise ValueError('validity shape mismatch')
        if np.any(valid & ~np.isfinite(values)):
            raise ValueError('nonfinite valid sample')
    b, a = coefficients(system, sample_rate)
    settle = max(1, int(np.ceil(np.log(1e-6) / np.log(abs(a[1]))))) if a[1] else 1
    out = np.full(values.shape, np.nan)
    good = np.zeros(values.shape, dtype=bool)
    boundaries = np.diff(np.r_[False, valid, False].astype(np.int8))
    for start, stop in zip(np.flatnonzero(boundaries == 1), np.flatnonzero(boundaries == -1)):
        filtered = signal.lfilter(b, a, values[start:stop])
        first = min(stop, start + settle)
        out[first:stop] = filtered[first-start:]
        good[first:stop] = True
    return out, good
