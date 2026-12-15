"""Experimental bidirectional frame comb; floating-point, offline only.

The motion decision uses a carrier-null lowpass and agreement between the two
references. It is independent of the spatial comb's potentially wrong Y/C split.
This cannot resolve composite signals that have identical space/time samples.
"""
from dataclasses import dataclass
import numpy as np
from .comb3d_reference import shift


@dataclass
class Settings:
    # Physical IRE, unlike the integer-scaled preference units in ld-decode.
    units_per_ire: float = 358.4
    luma_full: float = 1.0
    luma_off: float = 4.0
    agreement_full: float = 2.0
    agreement_off: float = 6.0
    scene_cut_mean: float = 10.0
    spatial_veto: bool = True


def lowpass(a):
    # Four-sample box twice: exact null at the pi/2 colour carrier.
    out = a
    for _ in range(2):
        out = sum(shift(out, dx=d) for d in (-1, 0, 1, 2)) / 4
    return out


def support(valid):
    """Conservative support for comparison, bandpass and spatial fallback."""
    out = np.ones_like(valid, dtype=bool)
    for dy in (-2, 0, 2):
        for dx in range(-6, 7):
            out &= shift(valid, dy=dy, dx=dx)
    return out


def confidence(error, full, off):
    return np.clip((off - error) / (off - full), 0, 1)


def frame(model, index, valid=None, epochs=None, settings=None):
    """Return a phase/provenance-gated symmetric temporal/spatial blend.

    valid has the same woven shape as model.raw. epochs is [frame, parity];
    each entry identifies the source session, not the NTSC colour-frame phase.
    A missing lookahead/history frame returns spatial separation.
    """
    s = settings or Settings()
    raw = model.raw
    spatial = model.c2[index]
    h, w = spatial.shape
    mask = np.zeros((h, w), bool)
    cfg = model.cfg
    mask[cfg.first_line:cfg.last_line, cfg.active_start:cfg.active_end] = True
    current_valid = np.ones_like(mask) if valid is None else support(valid[index].astype(bool))
    # Mark invalid centres instead of publishing a repaired-looking valid pixel.
    result = dict(c=spatial.copy(), alpha=np.zeros_like(spatial), valid=current_valid,
                  scene_cuts=[False, False], reason='missing_history_or_lookahead')
    if index == 0 or index == len(raw) - 1:
        return result
    allowed = mask.copy()
    for j in (index-1, index, index+1):
        if valid is not None:
            allowed &= support(valid[j].astype(bool))
    for j in (index-1, index+1):
        allowed &= (model.phase[j] != model.phase[index])[:, None]
        if epochs is not None:
            allowed &= (np.asarray(epochs)[j, np.arange(h) % 2] ==
                        np.asarray(epochs)[index, np.arange(h) % 2])[:, None]
    smooth = [lowpass(raw[j]) for j in (index-1, index, index+1)]
    differences = [abs(smooth[k]-smooth[1])/s.units_per_ire for k in (0, 2)]
    # Previous and next frames have the SAME carrier phase. Agreement can
    # therefore be measured before separation, including fine texture.
    agreement = abs(raw[index-1]-raw[index+1])/s.units_per_ire
    agreement = (shift(agreement, dx=-1)+2*agreement+shift(agreement, dx=1))/4
    motion = np.maximum(*differences)
    # Dilate moving regions over the temporal filter's horizontal footprint.
    motion = np.maximum.reduce([shift(motion, dx=d) for d in range(-4, 5)])
    agreement = np.maximum.reduce([shift(agreement, dx=d) for d in (-2, 0, 2)])
    alpha = confidence(motion, s.luma_full, s.luma_off)
    alpha *= confidence(agreement, s.agreement_full, s.agreement_off)
    # Pure frame consistency can alias moving carrier-frequency monochrome
    # into colour. Keep the verified field/line-aware decision as a veto.
    # This deliberately gives up recovery of some alternating-hue detail;
    # the aggressive alternative is preserved in the rejected v1 screen.
    reference = model.frame(index)
    if s.spatial_veto:
        allowed &= reference['temporal']
    cuts = []
    for difference in differences:
        cut = []
        for parity in (0, 1):
            region = allowed.copy(); region[1-parity::2] = False
            cut.append(bool(region.any() and difference[region].mean() > s.scene_cut_mean))
            if cut[-1]:
                allowed[parity::2] = False
        cuts.append(cut)
    alpha = np.where(allowed, alpha, 0)
    temporal = (model.band[index]-(model.band[index-1]+model.band[index+1])/2)/2
    # When two-sided agreement fails at a moving colour boundary, a qualified
    # single field/frame chosen by the reference may retain a sharper edge.
    # Its data, phase, epoch and motion must qualify independently of the pair.
    fallback = spatial.copy()
    same = model.phase[index] == np.r_[False,model.phase[index][:-1]]
    row = np.arange(h)
    temporal_fallback = np.zeros_like(mask)
    for k in range(4,8):
        if k == 4:
            fi = np.where(same,index-1,index); cy=np.clip(row-1,0,h-1)
        elif k == 5:
            fi = np.where(same,index,index+1); cy=np.clip(row+1,0,h-1)
        else:
            fi = np.full(h,index-1 if k==6 else index+1); cy=row
        eligible = mask & reference['eligibility'][k] & (reference['choice']==k)
        if valid is not None:
            supported=np.stack([support(v.astype(bool)) for v in valid])
            eligible &= current_valid & supported[fi,cy]
        if epochs is not None:
            ep=np.asarray(epochs)
            eligible &= (ep[fi,cy%2] == ep[index,row%2])[:,None]
        difference=abs(smooth[1]-lowpass(raw[fi,cy]))/s.units_per_ire
        eligible &= difference <= s.luma_off
        fallback=np.where(eligible,reference['c'],fallback)
        temporal_fallback |= eligible
    result.update(c=fallback+alpha*(temporal-fallback), alpha=alpha,
                  temporal_fallback=temporal_fallback,
                  scene_cuts=cuts, reason='bidirectional_consistency')
    return result
