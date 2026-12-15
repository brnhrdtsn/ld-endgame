"""Offline two-burst affine coordinates; requires a future qualified pilot.

Coordinates are Q8 source samples. No fixture truth enters this estimator.
This deliberately does not model an implementable 4096-sample-store schedule.
"""
import numpy as np


def correct(positions, boundaries, tags, pairs):
    positions = np.asarray(positions, dtype=np.int64)
    boundaries = np.asarray(boundaries, dtype=np.int64)
    tags = np.asarray(tags)
    pairs = np.asarray(pairs, dtype=bool)
    n = len(positions)
    if positions.shape != (n, 910) or boundaries.shape != (n, 2) or tags.shape != (n, 7) or pairs.shape != (n,):
        raise ValueError('expected complete lines, boundaries, seven tags and pair flags')
    result = positions.copy()
    applied = np.zeros(n, bool)
    # Twice the Q8 coordinate at the center of the 20-sample pilot.
    anchors = positions[:, 93] + positions[:, 94]
    for k in range(n-1):
        # Future pilot must be on the immediately following interval and share
        # measured phase origin. Descriptor qualification also excludes fields.
        if not (pairs[k+1] and tags[k,4] == 2 and tags[k+1,4] == 2
                and not tags[k+1,5] and not tags[k+1,6]
                and boundaries[k,1] == boundaries[k+1,0]):
            continue
        span = int(anchors[k+1]-anchors[k])
        if not 2*2422*256 <= span <= 2*2662*256:
            continue
        numerator = 1820*int(anchors[k]) + (2*np.arange(910)-187)*span
        result[k] = (numerator+1820)//3640
        applied[k] = True
    qualified = pairs & applied & np.r_[False, applied[:-1]]
    return result, applied, qualified
