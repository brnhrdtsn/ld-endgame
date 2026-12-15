"""Offline real-RF analytic-phase discriminator, before video deemphasis/TBC.

Frequency/IRE constants follow ld-decode core.py at revision
200b05d3ebff463002003be3d0dc0e8d1106abb3. No upstream implementation is copied.
This deliberately acausal whole-block reference is not a streaming design.
"""
from dataclasses import dataclass
import numpy as np
from scipy import signal, ndimage

PARAMETERS = {'NTSC': (8_100_000.0, 1_700_000.0 / 140),
              'PAL': (7_100_000.0, 8_000.0)}


@dataclass
class Demodulated:
    sample_index: np.ndarray  # interval starts; time is (index + 0.5) / fs
    frequency_hz: np.ndarray
    ire: np.ndarray
    valid: np.ndarray


def demodulate(codes, *, system, sample_rate=40_000_000.0, start_sample=0,
               cutoff_hz=4_500_000.0, taps=129, edge_guard=2048,
               envelope_floor=0.15):
    """Accept unsigned 10-bit real ADC codes, return N-1 interval estimates.

    IRE here is FM-derived composite level, not RGB or decoded luminance.
    No RF equalization, audio rejection, deemphasis or time-base correction.
    Invalid estimates are NaN. Edge exclusion is a test convention, not a
    bound on FFT artifacts for arbitrary recordings.
    """
    if system not in PARAMETERS:
        raise ValueError('system must be NTSC or PAL')
    x = np.asarray(codes)
    if x.ndim != 1 or not np.issubdtype(x.dtype, np.number) or np.iscomplexobj(x):
        raise ValueError('expected one-dimensional real ADC codes')
    if not np.all(np.isfinite(x)) or np.any((x < 0) | (x > 1023)) or np.any(x != np.floor(x)):
        raise ValueError('ADC codes must be finite integers in 0..1023')
    if not isinstance(taps, int) or taps < 3 or taps % 2 != 1:
        raise ValueError('taps must be odd and at least 3')
    if not np.isfinite(sample_rate) or sample_rate <= 0 or not np.isfinite(cutoff_hz) or not 0 < cutoff_hz < sample_rate / 2:
        raise ValueError('invalid sample rate or cutoff')
    if not isinstance(edge_guard, int) or edge_guard < taps or len(x) <= 2 * edge_guard + taps:
        raise ValueError('block too short or insufficient edge guard')
    if not np.isfinite(envelope_floor) or not 0 < envelope_floor < 1:
        raise ValueError('invalid envelope floor')
    if not isinstance(start_sample, int) or start_sample < 0 or start_sample + len(x) >= 2**63:
        raise ValueError('sample index outside supported int64 range')
    zero, slope = PARAMETERS[system]
    z = signal.hilbert((x.astype(np.float64) - 511.5) / 511.5)
    frequency = np.angle(z[1:] * np.conj(z[:-1])) * sample_rate / (2 * np.pi)
    usable = (np.abs(z[:-1]) >= envelope_floor) & (np.abs(z[1:]) >= envelope_floor)
    usable &= (frequency > 0) & (frequency < sample_rate / 2)
    # Centered FIR keeps output at the interval midpoint. It needs future RF.
    kernel = signal.firwin(taps, cutoff_hz, fs=sample_rate, window=('kaiser', 8.0))
    filtered = signal.fftconvolve(frequency, kernel, mode='same')
    invalid = ndimage.maximum_filter1d((~usable).astype(np.uint8), size=taps) != 0
    invalid[:edge_guard] = True
    invalid[-edge_guard:] = True
    filtered[invalid] = np.nan
    return Demodulated(np.arange(len(filtered), dtype=np.int64) + start_sample,
                       filtered, (filtered - zero) / slope, ~invalid)


def synthesize(levels, *, system, sample_rate=40_000_000.0, amplitude=0.8,
               noise_rms=0.0, carrier_offset_hz=0.0, seed=1):
    """Known interval-frequency stimulus, no disc/channel/preemphasis model.

    Level n sets the phase increment from sample n to n+1. Amplitude may be a
    per-sample array, enabling deterministic modulation/dropout tests.
    """
    if system not in PARAMETERS:
        raise ValueError('system must be NTSC or PAL')
    levels = np.asarray(levels, dtype=float)
    if levels.ndim != 1 or len(levels) < 2 or not np.all(np.isfinite(levels)):
        raise ValueError('invalid level vector')
    if not np.isfinite(sample_rate) or sample_rate <= 0 or not np.isfinite(noise_rms) or noise_rms < 0:
        raise ValueError('invalid rate/noise')
    amplitude = np.broadcast_to(np.asarray(amplitude, dtype=float), levels.shape)
    if not np.all(np.isfinite(amplitude)) or np.any((amplitude < 0) | (amplitude > 1)):
        raise ValueError('invalid amplitude')
    zero, slope = PARAMETERS[system]
    frequency = zero + slope * levels + carrier_offset_hz
    if not np.all(np.isfinite(frequency)) or np.any((frequency <= 0) | (frequency >= sample_rate / 2)):
        raise ValueError('stimulus instantaneous frequency aliases')
    phase = np.concatenate(([0.37], 0.37 + np.cumsum(2 * np.pi * frequency[:-1] / sample_rate)))
    analog = amplitude * np.cos(phase) + np.random.default_rng(seed).normal(0, noise_rms, len(levels))
    return np.clip(np.rint(511.5 + 511.5 * analog), 0, 1023).astype(np.uint16)
