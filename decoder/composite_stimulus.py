"""Deterministic horizontal-line fixtures, NOT complete encoded disc fields.

Blanking-relative levels; NTSC setup fixed at zero for these diagnostic ramps.
No chroma picture, VBI/field sync, audio, optical channel, or timing jitter.
"""
from dataclasses import dataclass
import numpy as np
from scipy import signal
from decoder.video_deemphasis import coefficients
from decoder.video_fm import synthesize

@dataclass(frozen=True)
class LineFormat:
    line_seconds: float
    fsc_hz: float
    sync_ire: float
    burst_start: float
    burst_stop: float
    active_start: float
    active_stop: float

FORMATS = {
    'NTSC': LineFormat(227.5 / (315e6 / 88), 315e6 / 88, -40, 5.3e-6, 7.8e-6, 9.45e-6,
                       227.5 / (315e6 / 88) - 1e-6),
    'PAL': LineFormat(64e-6, 4_433_618.75, -0.3 * 100 / 0.7, 5.6e-6, 7.85e-6, 10.5e-6, 62.5e-6),
}


def generate(system, *, lines=32, sample_rate=40_000_000.0, noise_rms=0.0):
    if system not in FORMATS or not isinstance(lines, int) or lines < 4:
        raise ValueError('supported format and at least four lines required')
    if not np.isfinite(sample_rate) or sample_rate <= 12_000_000:
        raise ValueError('sample rate insufficient for fixture shaping')
    fmt = FORMATS[system]
    n = np.arange(int(np.ceil(lines * fmt.line_seconds * sample_rate)))
    time = n / sample_rate
    line = np.floor(time / fmt.line_seconds).astype(int)
    local = time - line * fmt.line_seconds  # no rounded samples-per-line drift
    levels = np.zeros(len(n))
    levels[local < 4.7e-6] = fmt.sync_ire
    burst = (local >= fmt.burst_start) & (local < fmt.burst_stop)
    phase = np.pi + (np.where(line % 2, -1, 1) * np.pi / 4 if system == 'PAL' else 0)
    levels[burst] = 20 * np.sin(2 * np.pi * fmt.fsc_hz * time[burst] + np.broadcast_to(phase, n.shape)[burst])
    active = (local >= fmt.active_start) & (local < fmt.active_stop)
    fraction = np.clip((local - fmt.active_start) / (fmt.active_stop - fmt.active_start), 0, 0.999999)
    levels[active] = (np.floor(fraction[active] * 6) * 20)
    # Explicit fixture bandwidth, not a disc/channel response specification.
    kernel = signal.firwin(129, 5_200_000, fs=sample_rate, window=('kaiser', 8))
    truth = signal.fftconvolve(levels, kernel, mode='same')
    b, a = coefficients(system, sample_rate, inverse=True)
    emphasized = signal.lfilter(b, a, truth)
    rf = synthesize(emphasized, system=system, sample_rate=sample_rate, noise_rms=noise_rms)
    return dict(rf=rf, truth_ire=truth[:-1], preemphasis_ire=emphasized[:-1],
                time_seconds=time[:-1], line=line[:-1], local_seconds=local[:-1],
                burst=burst[:-1], active=active[:-1])
