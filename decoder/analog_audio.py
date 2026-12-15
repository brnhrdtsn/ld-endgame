"""Offline NTSC analog FM audio experiment; no audio TBC or CX expansion.

Carrier/time constants referenced from happycube/ld-decode lddecode/core.py.
Independent implementation. Input is untouched 40 MSPS unsigned ADC codes.
Output units are Hz deviation after deemphasis, not calibrated sound level.
"""
import argparse
import hashlib
import json
from pathlib import Path

import numpy as np
from scipy import signal
from scipy.io import wavfile
from decoder.rf_conditioning import read_lds

RF_RATE = 40_000_000
PCM_RATE = 48_000
CARRIERS = np.array([146.25, 178.75]) * (315e6 / 88 / 227.5)


def decode_block(codes):
    """Centered finite FIRs plus causal deemphasis; discard 5 ms at each edge.

    Validity is only an experimental carrier-envelope check, not a disc defect
    detector or AC-3 discriminator. Invalid support is muted and reported.
    """
    codes = np.asarray(codes)
    if (codes.ndim != 1 or len(codes) < 400_000 or
            not np.all(np.isfinite(codes)) or
            np.any((codes < 0) | (codes > 1023)) or
            np.any(codes != np.floor(codes))):
        raise ValueError("expected >=10 ms of unsigned 10-bit RF at 40 MSPS")
    # Common anti-alias decimation retains both carriers, rejects video RF.
    rf = signal.resample_poly(codes.astype(float) - 511.5, 1, 5,
                              window=('kaiser', 9))
    t = np.arange(len(rf)) / 8_000_000
    channel_filter = signal.firwin(801, 150_000, fs=8_000_000,
                                   window=('kaiser', 9))
    audio_filter = signal.firwin(401, 20_000, fs=400_000,
                                 window=('kaiser', 9))
    b, a = signal.bilinear([5.3e-6, 1], [75e-6, 1], fs=400_000)
    channels, masks, levels = [], [], []
    for carrier in CARRIERS:
        base = signal.resample_poly(rf * np.exp(-2j*np.pi*carrier*t),
                                    1, 20, window=channel_filter)
        envelope = np.abs(base)
        good = (envelope[:-1] >= 1.0) & (envelope[1:] >= 1.0)
        deviation = np.angle(base[1:] * base[:-1].conj()) * 400_000/(2*np.pi)
        # Half-sample midpoint is retained in output provenance.
        deviation[~good] = 0
        filtered = signal.fftconvolve(deviation, audio_filter, mode='same')
        filtered = signal.lfilter(b, a, filtered)
        pcm = signal.resample_poly(filtered, 3, 25, window=('kaiser', 9))
        # Conservative +/-1 ms propagation around weak-carrier intervals.
        from scipy.ndimage import maximum_filter1d
        bad = maximum_filter1d((~good).astype(np.uint8), size=801)
        positions = np.minimum(np.rint(np.arange(len(pcm))*25/3).astype(int),
                               len(bad)-1)
        valid = bad[positions] == 0
        valid[:240] = False
        valid[-240:] = False
        pcm[~valid] = 0
        channels.append(pcm)
        masks.append(valid)
        levels.append(float(np.median(envelope[2000:-2000])))
    return np.column_stack(channels), np.column_stack(masks), levels


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('source', type=Path)
    p.add_argument('output', type=Path)
    p.add_argument('--start', type=int, default=40_000_000)
    p.add_argument('--seconds', type=int, default=10)
    p.add_argument('--full-scale-hz', type=float, default=200_000)
    args = p.parse_args()
    if args.start < 200_000 or args.seconds <= 0 or args.full_scale_hz <= 0:
        p.error('start >=200000, seconds >0 and full-scale-hz >0 required')
    chunks, masks, levels = [], [], []
    digest = hashlib.sha256()
    # 100 ms payload with 5 ms context at each side; bounded RF working set.
    for k in range(args.seconds*10):
        codes = read_lds(args.source, args.start+k*4_000_000-200_000, 4_400_000)
        if len(codes) != 4_400_000:
            raise ValueError('insufficient RF including filter context')
        digest.update(codes.astype('<u2').tobytes())
        pcm, valid, envelope = decode_block(codes)
        chunks.append(pcm[240:5040])
        masks.append(valid[240:5040])
        levels.append(envelope)
    pcm, valid = np.concatenate(chunks), np.concatenate(masks)
    scaled = pcm/args.full_scale_hz
    args.output.parent.mkdir(parents=True, exist_ok=True)
    wavfile.write(args.output, PCM_RATE,
                  np.rint(np.clip(scaled, -1, 1)*32767).astype('<i2'))
    report = dict(source=str(args.source), first_rf_sample=args.start,
                  first_interval_midpoint_rf_samples=args.start+50,
                  rf_rate=RF_RATE, pcm_rate=PCM_RATE, samples=len(pcm),
                  carriers_hz=CARRIERS.tolist(), full_scale_hz=args.full_scale_hz,
                  invalid_samples=(~valid).sum(axis=0).tolist(),
                  clipped_samples=(np.abs(scaled)>1).sum(axis=0).tolist(),
                  rms_hz=np.sqrt(np.mean(pcm**2, axis=0)).tolist(),
                  median_envelope_codes=np.median(levels, axis=0).tolist(),
                  context_codes_sha256=digest.hexdigest(),
                  limitations='Offline analog FM candidate; no audio TBC, CX, AC-3 detection, absolute level calibration, HDMI or FPGA implementation. Deemphasis phase remains causal.')
    args.output.with_suffix('.json').write_text(json.dumps(report, indent=2)+'\n')
    np.savez_compressed(args.output.with_suffix('.npz'), valid=valid,
                        deviation_hz=pcm)
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
