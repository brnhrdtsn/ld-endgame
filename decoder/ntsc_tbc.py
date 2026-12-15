"""Offline NTSC line TBC reference; no concealment or burst-phase servo.

910 samples per full line is four times the nominal colour-subcarrier rate.
Rows are diagnostic field-relative slots, not HDMI or broadcast line numbers.
"""
from dataclasses import dataclass
import numpy as np

FS = 40_000_000
LINE_SAMPLES = FS * 1001 / 15_750_000
OUTPUT_SAMPLES = 910
TAPS = 96
CUTOFF_HZ = 5_600_000


@dataclass
class Corrected:
    ire: np.ndarray
    valid: np.ndarray
    source_position: np.ndarray  # fractional input interval index
    line_start: np.ndarray
    line_end: np.ndarray
    row_good: np.ndarray
    reason: np.ndarray
    fields: list


def interpolate(values, valid, positions):
    """96-tap Kaiser-windowed sinc, unity DC, explicit support validity.

    Includes a provisional anti-alias low-pass for 40 MSPS -> about 14.3 MSPS.
    No extrapolation or renormalization around missing input samples.
    """
    values = np.asarray(values, dtype=float)
    valid = np.asarray(valid, dtype=bool)
    positions = np.asarray(positions, dtype=float)
    if values.ndim != 1 or valid.shape != values.shape or positions.ndim != 1:
        raise ValueError('expected one-dimensional samples, validity and positions')
    if not np.all(np.isfinite(positions)) or np.any(valid & ~np.isfinite(values)):
        raise ValueError('nonfinite valid data or position')
    if len(values) == 0:
        raise ValueError('empty sample input')
    if np.any(abs(positions) >= 2**52):
        raise ValueError('position outside exact local index range')
    indices = np.floor(positions).astype(np.int64)[:, None] + np.arange(-47, 49)
    inside = (indices >= 0) & (indices < len(values))
    safe = np.clip(indices, 0, len(values) - 1)
    good = np.all(inside & valid[safe], axis=1)
    distance = indices - positions[:, None]
    weights = (2 * CUTOFF_HZ / FS) * np.sinc((2 * CUTOFF_HZ / FS) * distance)
    weights *= np.kaiser(TAPS, 8)[None, :]
    weights /= weights.sum(axis=1)[:, None]
    out = np.sum(np.where(valid[safe], values[safe], 0) * weights, axis=1)
    out[~good] = np.nan
    return out, good


def refine_edge(values, valid, coarse):
    """Interpolate the -20 IRE falling crossing close to a qualified edge.

    Detector hysteresis qualifies the pulse; this only refines its timestamp.
    Ambiguous/missing crossings are rejected, not replaced by a guessed phase.
    """
    first, stop = max(0, int(coarse) - 6), min(len(values) - 1, int(coarse) + 2)
    choices = []
    for i in range(first, stop):
        if valid[i] and valid[i+1] and values[i] >= -20 and values[i+1] < -20:
            choices.append(i + (-20 - values[i]) / (values[i+1] - values[i]))
    return float(choices[0]) if len(choices) == 1 else None


def correct(values, valid, sync, *, start_sample=0):
    """Return 263 fixed slots per observed field, with invalid rows retained.

    Field-relative slot zero is OE1 for parity 0, OE2+H/2 for parity 1. The
    last crossing/partial line is not fabricated. Unknown fields stay invalid.
    Calls use a contiguous input array; start_sample maps absolute sync indices
    to local array indices. Processing is offline and requires future samples.
    """
    values = np.asarray(values, dtype=float)
    valid = np.asarray(valid, dtype=bool)
    if values.ndim != 1 or valid.shape != values.shape or np.any(valid & ~np.isfinite(values)):
        raise ValueError('invalid sample array or validity')
    if not isinstance(start_sample, int) or start_sample < 0 or start_sample + len(values) >= 2**40:
        raise ValueError('absolute indices exceed float64 fractional timestamp range')
    fields = sync['fields']
    starts = [p['start'] for p in fields]
    line_starts = [p['start'] for p in sync['lines']]
    if any(b <= a for a, b in zip(starts, starts[1:])) or any(b <= a for a, b in zip(line_starts, line_starts[1:])):
        raise ValueError('sync events must be strictly ordered')
    shape = (len(fields), 263, OUTPUT_SAMPLES)
    output = np.full(shape, np.nan)
    source = np.full(shape, np.nan)
    good = np.zeros(shape, dtype=bool)
    lefts = np.full(shape[:2], np.nan)
    rights = np.full(shape[:2], np.nan)
    reasons = np.full(shape[:2], 'missing_sync', dtype='U24')
    metadata = []
    refined = []
    for event in sync['lines']:
        edge = refine_edge(values, valid, event['start'] - start_sample)
        refined.append((event, edge))
    for f, event in enumerate(fields):
        anchor = refine_edge(values, valid, event['start'] - start_sample)
        info = dict(event, refined_start=None if anchor is None else anchor + start_sample,
                    estimated_line_samples=None)
        metadata.append(info)
        if not event['parity_known'] or event['parity'] not in (0, 1):
            reasons[f, :] = 'unknown_field'
            continue
        if anchor is None:
            reasons[f, :] = 'field_edge_invalid'
            continue
        # Median period is used only to assign slots. Each resampling interval
        # uses its two measured boundaries, not a predicted constant line rate.
        candidates = [(p, edge) for p, edge in refined if edge is not None
                      and anchor <= edge < anchor + 263.2 * LINE_SAMPLES]
        deltas = np.diff([edge for _, edge in candidates])
        periods = deltas[(deltas > .95 * LINE_SAMPLES) & (deltas < 1.05 * LINE_SAMPLES)]
        if len(periods) < 3:
            reasons[f, :] = 'no_line_period'
            continue
        period = float(np.median(periods))
        info['estimated_line_samples'] = period
        phase = .5 * event['parity']
        slots = {}
        for p, edge in candidates:
            position = (edge - anchor) / period - phase
            slot = int(np.rint(position))
            if 0 <= slot <= 263 and abs(position - slot) < .1:
                slots.setdefault(slot, []).append((p, edge))
        for slot in range(263):
            if phase + slot + 1 > 262.5:
                reasons[f, slot] = 'partial_line'
                continue
            a, b = slots.get(slot, []), slots.get(slot + 1, [])
            if not a or not b:
                continue
            if len(a) != 1 or len(b) != 1:
                reasons[f, slot] = 'ambiguous_sync'
                continue
            (pa, left), (pb, right) = a[0], b[0]
            if not pa['locked'] or not pb['locked']:
                reasons[f, slot] = 'unlocked'
                continue
            if pb['missed'] or not .95 * LINE_SAMPLES <= right - left <= 1.05 * LINE_SAMPLES:
                reasons[f, slot] = 'missing_boundary'
                continue
            # Do not allow a valid-looking interval to cross a known new field.
            if f + 1 < len(fields) and right > fields[f+1]['start'] - start_sample:
                reasons[f, slot] = 'field_boundary'
                continue
            positions = left + np.arange(OUTPUT_SAMPLES) * (right - left) / OUTPUT_SAMPLES
            y, mask = interpolate(values, valid, positions)
            output[f, slot], good[f, slot] = y, mask
            source[f, slot] = positions + start_sample
            lefts[f, slot], rights[f, slot] = left + start_sample, right + start_sample
            reasons[f, slot] = 'good' if mask.all() else 'invalid_support'
    for f, info in enumerate(metadata):
        info['continuity_from_previous'] = 'first_observed'
        if f:
            previous = metadata[f-1]
            period = previous['estimated_line_samples']
            if not period or not info['parity_known'] or not previous['parity_known']:
                info['continuity_from_previous'] = 'unknown'
            else:
                separation = info['start'] - previous['start']
                adjacent = .95*262.5*period <= separation <= 1.05*262.5*period
                adjacent &= info['parity'] != previous['parity']
                info['continuity_from_previous'] = 'observed_adjacent' if adjacent else 'unconfirmed_gap'
    return Corrected(output, good, source, lefts, rights, np.all(good, axis=2), reasons, metadata)
