"""Offline audio time mapping from qualified video sync anchors.

27 MHz media ticks, 48 kHz PCM, 40 MSPS RF. Absolute counters stay integers;
only bounded differences enter floating point. No extrapolation/concealment.
"""
from dataclasses import dataclass
import numpy as np

RF_RATE = 40_000_000
MEDIA_RATE = 27_000_000
PCM_RATE = 48_000
LINE_TICKS = 1716


@dataclass(frozen=True)
class Anchor:
    tick: int
    rf_index: int
    phase: int = 0  # 1/256 RF sample
    epoch: int = 0
    good: bool = True


@dataclass(frozen=True)
class FieldStart:
    rf_index: int  # qualified first equalizing pulse, as ntsc_sync emits it
    parity: int
    epoch: int = 0
    good: bool = True


@dataclass
class Result:
    pcm: np.ndarray
    valid: np.ndarray
    source_pcm_position: np.ndarray
    first_frame: int
    epoch: int
    estimated_timing: np.ndarray


def resample(pcm, valid, *, source_first_rf, anchors, first_frame, frames,
             epoch=0, fields=()):
    """Map a fixed 48 kHz media interval into RF-clocked 48 kHz stereo input.

    source_first_rf is the integer midpoint of the first input PCM interval.
    first_frame is an absolute media PCM counter. Anchor ticks and frame
    counters must share one explicitly established media epoch.
    Reject gaps > one line unless explicitly bracketed by qualified field
    metadata, and speeds outside +/-2%; no extrapolation or automatic holdover.
    A 64-tap windowed sinc at 20 kHz provides bounded anti-alias headroom.
    """
    pcm, valid = np.asarray(pcm, float), np.asarray(valid, bool)
    if (pcm.ndim != 2 or pcm.shape[1] != 2 or valid.shape != pcm.shape or
            len(pcm) < 64 or np.any(valid & ~np.isfinite(pcm))):
        raise ValueError('expected stereo PCM and matching validity')
    for value in [source_first_rf, first_frame, epoch, frames]:
        if not isinstance(value, int) or not 0 <= value < 2**64:
            raise ValueError('counters must be nonnegative uint64 integers')
    if frames > 480000 or first_frame+frames >= 2**64:
        raise ValueError('bounded calls support at most ten seconds')
    if len(anchors) < 2:
        raise ValueError('two anchors required')
    for anchor in anchors:
        for value in [anchor.tick, anchor.rf_index, anchor.epoch]:
            if not isinstance(value, int) or not 0 <= value < 2**64:
                raise ValueError('invalid anchor counter')
        if not isinstance(anchor.phase, int) or not 0 <= anchor.phase < 256:
            raise ValueError('invalid fractional RF phase')
    origin = anchors[0].tick
    ticks = np.array([a.tick-origin for a in anchors], dtype=float)
    if ticks[-1] > MEDIA_RATE*11 or np.any(np.diff(ticks) <= 0):
        raise ValueError('unordered or unbounded anchor times')
    rf = np.array([a.rf_index-source_first_rf+a.phase/256
                   for a in anchors])
    if np.any(abs(rf) > RF_RATE*11):
        raise ValueError('RF positions must be local to the supplied PCM')
    # Integer subtraction BEFORE float conversion preserves high counters.
    numerator = first_frame*MEDIA_RATE-origin*PCM_RATE
    if abs(numerator) > MEDIA_RATE*PCM_RATE*11:
        raise ValueError('requested timeline too far from anchors')
    target = numerator/PCM_RATE + np.arange(frames)*(MEDIA_RATE/PCM_RATE)
    segment = np.searchsorted(ticks, target, side='right')-1
    bounded = (segment >= 0) & (segment < len(anchors)-1)
    safe = np.clip(segment, 0, len(anchors)-2)
    dt = np.diff(ticks)
    dr = np.diff(rf)
    speed = dr/dt * MEDIA_RATE/RF_RATE
    pair_good = np.array([a.good and b.good and a.epoch == b.epoch == epoch
                          for a, b in zip(anchors, anchors[1:])])
    bridge = np.zeros(len(dt), dtype=bool)
    nominal_rf_line = RF_RATE*LINE_TICKS/MEDIA_RATE
    for field in fields:
        if (not isinstance(field.rf_index, int) or not 0 <= field.rf_index < 2**64
                or field.parity not in (0, 1) or not isinstance(field.epoch, int)
                or not 0 <= field.epoch < 2**64):
            raise ValueError('invalid qualified field metadata')
        if not field.good or field.epoch != epoch:
            continue
        local = field.rf_index-source_first_rf
        # Bracket the known equalizing/vertical interval plus H-lock acquisition.
        # Actual surveyed RTL gaps span 12H. Never bridge an arbitrary active gap.
        bridge |= ((dt >= 9*LINE_TICKS) & (dt <= 13*LINE_TICKS) &
                   (local-rf[:-1] >= 0) &
                   (local-rf[:-1] <= 1.1*nominal_rf_line) &
                   (rf[1:]-local >= 8*nominal_rf_line) &
                   (rf[1:]-local <= 12.2*nominal_rf_line))
    pair_good &= ((dt <= LINE_TICKS) | bridge) & (speed >= .98) & (speed <= 1.02)
    mapped = bounded & pair_good[safe]
    positions = (rf[safe]+(target-ticks[safe])*dr[safe]/dt[safe])*PCM_RATE/RF_RATE
    out = np.zeros((frames, 2))
    out_good = np.zeros((frames, 2), dtype=bool)
    # Bound temporary matrices even for a long output request.
    for start in range(0, frames, 2048):
        stop = min(start+2048, frames)
        pos = positions[start:stop]
        indices = np.floor(pos).astype(np.int64)[:, None]+np.arange(-31, 33)
        inside = (indices >= 0) & (indices < len(pcm))
        read = np.clip(indices, 0, len(pcm)-1)
        weights = (40000/PCM_RATE)*np.sinc((40000/PCM_RATE)*(indices-pos[:, None]))
        weights *= np.kaiser(64, 8)
        weights /= weights.sum(axis=1)[:, None]
        good = (np.all(inside[:, :, None] & valid[read], axis=1) &
                mapped[start:stop, None])
        data = np.sum(weights[:, :, None]*np.where(valid[read], pcm[read], 0), axis=1)
        out[start:stop] = np.where(good, data, 0)
        out_good[start:stop] = good
    positions[~mapped] = np.nan
    return Result(out, out_good, positions, first_frame, epoch, mapped & bridge[safe])
