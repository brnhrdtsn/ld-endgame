"""Controlled NTSC interlaced field timing, not a complete disc/channel model."""
import numpy as np
from scipy import ndimage, signal
from decoder.video_deemphasis import coefficients
from decoder.video_fm import synthesize

FS = 40_000_000
H = FS * 1001 / 15_750_000  # samples/line, exact 60000/1001 fields/s
FSC = 315e6 / 88


def generate(*, fields=3, jitter_us=0., rate_ppm=0., noise_rms=0.,
             missing_h=(), missing_vertical=(), full_band_burst=False, chroma_pattern=None):
    """Start with 16 lines of acquisition preroll; field zero is aligned OE1.

    Missing H indices refer to global nominal lines. Missing vertical entries
    are (field, pulse index 0..17). Jitter warps the entire waveform, not just
    sync edges. Optional diagnostic quadrature colour bars are not calibrated
    broadcast bars. No PAL, VBI payload or audio is modeled.
    """
    if not isinstance(fields, int) or fields < 1 or fields > 8:
        raise ValueError('fields must be in 1..8')
    if not np.isfinite(jitter_us) or not 0 <= jitter_us <= 2:
        raise ValueError('jitter must be in 0..2 us')
    if not np.isfinite(rate_ppm) or abs(rate_ppm) > 2000:
        raise ValueError('rate error exceeds fixture range')
    if chroma_pattern not in (None, 'bars', 'line_detail'):
        raise ValueError('unknown chroma pattern')
    missing_h, missing_vertical = set(missing_h), set(missing_vertical)
    half_count = 32 + 525 * fields + 32
    nominal = np.arange(half_count + 1) * H / 2
    actual = nominal * (1 + rate_ppm * 1e-6) + jitter_us * 40 * np.sin(2 * np.pi * np.arange(half_count + 1) / 54)
    if np.any(np.diff(actual) <= 0):
        raise ValueError('non-monotonic time warp')
    n = np.arange(int(np.ceil(actual[-1])))
    coordinate = np.interp(n, actual, nominal)
    line = np.floor(coordinate / H).astype(int)
    local = (coordinate - line * H) / FS
    field = np.floor((coordinate - 16 * H) / (262.5 * H)).astype(int)
    field_local = coordinate - 16 * H - field * 262.5 * H
    levels = np.zeros(len(n))
    picture = (field >= 0) & (field < fields) & (field_local >= 21 * H)
    picture &= (field_local < 262.5 * H - 1.5e-6 * FS)
    active = picture & (local >= 9.45e-6) & (local < H / FS - 1.5e-6)
    step = np.clip(np.floor((local - 9.45e-6) / (H / FS - 10.95e-6) * 6), 0, 5)
    levels[active] = 7.5 + 18.5 * step[active]
    chroma_i=np.zeros(len(n)); chroma_q=np.zeros(len(n))
    if chroma_pattern is not None:
        # Deliberately specified in composite IRE quadratures, not RGB/SMPTE bars.
        bars=np.array([[65,0,0],[50,20,0],[50,0,20],[50,-20,0],[50,0,-20],[30,14,14]])
        choice=step.astype(int)
        levels[active]=bars[choice[active],0]
        chroma_i[active]=bars[choice[active],1]
        chroma_q[active]=bars[choice[active],2]
        if chroma_pattern=='line_detail':
            odd=active & ((line%2)==1)
            levels[odd]+=10
            chroma_i[odd]*=-1
    # Diagnostic burst on picture lines only. Four-field colour framing and
    # exact vertical burst-blanking rules are outside this sync fixture.
    burst = picture & (local >= 5.3e-6) & (local < 7.8e-6)
    if not full_band_burst:
        levels[burst] = 20 * np.sin(2 * np.pi * FSC * coordinate[burst] / FS + np.pi)
    pulses = []
    for half in range(half_count):
        f = (half - 32) // 525
        rel = (half - 32) % 525
        if 0 <= f < fields and rel < 18:
            kind = 2 if rel < 6 or rel >= 12 else 3
            width = (2.3 if kind == 2 else 27.1) * 40
            missing = (f, rel) in missing_vertical
        elif half % 2 == 0:
            kind, width = 1, 4.7 * 40
            missing = half // 2 in missing_h
        else:
            continue
        start = actual[half]
        stop = np.interp(nominal[half] + width, nominal, actual)
        if not missing:
            levels[int(np.ceil(start)):int(np.ceil(stop))] = -40
        pulses.append((kind, float(start), float(stop), missing))
    # 10..90% edge about 0.19 us; separate from FM channel shaping.
    truth = ndimage.gaussian_filter1d(levels, 3., mode='nearest')
    if full_band_burst:
        # Shape the burst envelope without low-pass filtering its carrier.
        envelope = ndimage.gaussian_filter1d(burst.astype(float), 3., mode='nearest')
        truth += 20 * envelope * np.sin(2 * np.pi * FSC * coordinate / FS + np.pi)
    colour_truth={}
    if chroma_pattern is not None:
        y_truth=truth.copy()
        i_truth=ndimage.gaussian_filter1d(chroma_i,3.,mode='nearest')
        q_truth=ndimage.gaussian_filter1d(chroma_q,3.,mode='nearest')
        angle=2*np.pi*FSC*coordinate/FS+np.pi
        c_truth=i_truth*np.sin(angle)+q_truth*np.cos(angle)
        truth+=c_truth
        # y_with_burst includes sync/blanking/burst; active interiors isolate Y.
        colour_truth=dict(y_with_burst_ire=y_truth[:-1],chroma_ire=c_truth[:-1],
                          i_ire=i_truth[:-1],q_ire=q_truth[:-1],active=active[:-1])
    b, a = coefficients('NTSC', inverse=True)
    emphasized = signal.lfilter(b, a, truth)
    rf = synthesize(emphasized, system='NTSC', noise_rms=noise_rms)
    return dict(**colour_truth,rf=rf, truth_ire=truth[:-1], pulses=pulses,
                warp_nominal=nominal, warp_actual=actual,
                field_starts=actual[32 + np.arange(fields) * 525],
                settings=dict(fields=fields, jitter_us=jitter_us, rate_ppm=rate_ppm,
                              noise_rms=noise_rms, missing_h=sorted(missing_h),
                              missing_vertical=sorted(missing_vertical), full_band_burst=full_band_burst,
                              **({"chroma_pattern":chroma_pattern} if chroma_pattern else {})))
