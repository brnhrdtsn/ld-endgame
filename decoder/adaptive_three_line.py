"""Offline Q12 spatial three-line experiment; production oracle is unchanged."""
import numpy as np
from decoder.fixed_ntsc_comb import separate, convolution


def separate_three(x, good, pairs, *, five_tap=False):
    """pairs[r] qualifies r-1/r; never cross a missing line or field boundary.

    Reuse existing low-frequency similarity on each side. Normalize the two
    directional corrections, retaining the stronger side's fallback strength.
    This is our heuristic, not a port of ld-decode's adaptive algorithm.
    """
    base = separate(x, good, pairs)
    x = np.asarray(x, dtype=np.int64)
    safe = np.where(good, x, 0)
    reverse_pairs = np.zeros_like(pairs, dtype=bool)
    reverse_pairs[1:] = np.asarray(pairs)[1:][::-1]
    reverse = separate(x[::-1], good[::-1], reverse_pairs)
    wp, wn = base['weight'], reverse['weight'][::-1]
    h = base['h']
    if five_tap:
        h = (convolution(safe, np.array([-1, 0, 2, 0, -1])) + 2) // 4
    hp = np.vstack((h[:1], h[:-1]))
    hn = np.vstack((h[1:], h[-1:]))
    total = wp + wn
    strength = np.maximum(wp, wn)
    numerator = strength * (wp * (h + hp) + wn * (h + hn))
    denominator = 8192 * np.maximum(total, 1)
    correction = (numerator + denominator // 2) // denominator
    c = h - correction
    return dict(y=safe-c, c=c, valid=base['valid'], previous_weight=wp,
                next_weight=wn, h=h)
