"""Generate IEC 60857 PAL analog FM audio DSP coefficients (`fpga/data/coeff_pal.bin`).

PAL LaserDisc analog FM audio specification (IEC 60857):
  - Left carrier (Ch 1):   683,593.75 Hz = 43.75 * 15,625 Hz = (350 / 4096) * 8.0 MHz
  - Right carrier (Ch 2): 1,066,406.25 Hz = 68.25 * 15,625 Hz = (546 / 4096) * 8.0 MHz
  - Peak deviation:       +/-100 kHz (200 kHz full-scale normalization matches NTSC)
  - De-emphasis:          50 us (vs 75 us for NTSC) at fs = 400 kHz

Reuses the exact untouched FPGA `audio_fir_240` (/5 40->8 MSPS common decimator,
0..3.5 MHz passband) and the exact binary layout consumed by `host/hps_analog_bench.cpp`
(`analog-adc` argv[5]):
  - common[101], channel[801], low[401], res[504], osc[4096], (b0, b1, a1, step_l, step_r)
  - Total: 5,908 little-endian int32 words = 23,632 bytes.
"""
from __future__ import annotations

import argparse
import hashlib
import struct
from pathlib import Path
import numpy as np
from scipy import signal

RF_RATE = 40_000_000.0
COMMON_RATE = 8_000_000.0
DEMOD_RATE = 400_000.0
PAL_CARRIERS_HZ = np.array([683_593.75, 1_066_406.25], dtype=np.float64)


def quant_fir(k: np.ndarray) -> np.ndarray:
    q = np.floor(k * 131072.0 + 0.5).astype(np.int64)
    q[len(q) // 2] += 131072 - int(q.sum())
    return q


def build_pal_coefficients() -> tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray, tuple[int, int, int], np.ndarray, np.ndarray]:
    # Common 40->8 MSPS anti-alias FIR (identical to FPGA audio_fir_240)
    common = quant_fir(signal.firwin(101, 1.0 / 5.0, window=("kaiser", 9)))
    # 8 MSPS -> 400 kHz (/20) IQ channel filter: 135 kHz cutoff gives 0.00 dB flat
    # +/-120 kHz Carson passband and >90 dB rejection of the adjacent carrier (382.8 kHz away).
    channel = quant_fir(signal.firwin(801, 135_000.0, fs=COMMON_RATE, window=("kaiser", 9)))
    # 400 kHz -> 50 kHz (/8) 20 kHz audio low-pass filter
    low = quant_fir(signal.firwin(401, 20_000.0, fs=DEMOD_RATE, window=("kaiser", 9)))
    # 50 kHz -> 48 kHz (24/25) polyphase resampler
    res = np.rint(signal.firwin(481, 1.0 / 25.0, window=("kaiser", 9)) * 24.0 * 131072.0).astype(np.int64)
    res = np.pad(res, (0, 23))
    # IEC 60857 PAL 50 us de-emphasis IIR at fs = 400 kHz (matching NTSC 5.3 us shelf structure)
    b, a = signal.bilinear([5.3e-6, 1.0], [50e-6, 1.0], fs=DEMOD_RATE)
    b0 = int(round(b[0] * 131072.0))
    a1 = int(round(-a[1] * 131072.0))
    b1 = 131072 - b0 - a1
    # 12-bit cosine LUT
    osc = np.clip(np.rint(np.cos(np.arange(4096) * 2.0 * np.pi / 4096.0) * 32768.0), -32767, 32767).astype(np.int64)
    # Exact 32-bit NCO steps at 8.000000 MHz:
    #   683,593.75 / 8e6 * 2^32 = 367,001,600 (0x15E00000 exact)
    # 1,066,406.25 / 8e6 * 2^32 = 572,522,496 (0x22200000 exact)
    steps = np.rint(PAL_CARRIERS_HZ / COMMON_RATE * (2**32)).astype(np.int64)
    assert int(steps[0]) == 0x15E00000, f"Unexpected PAL L step: {steps[0]}"
    assert int(steps[1]) == 0x22200000, f"Unexpected PAL R step: {steps[1]}"
    return common, channel, low, res, (b0, b1, a1), osc, steps


def verify_config_bounds(
    common: np.ndarray,
    channel: np.ndarray,
    low: np.ndarray,
    res: np.ndarray,
    de: tuple[int, int, int],
    osc: np.ndarray,
    steps: np.ndarray,
) -> None:
    """Enforce the exact runtime assertions of host/hps_analog_bench.cpp Config()."""
    for name, arr, expected_n in (
        ("common", common, 101),
        ("channel", channel, 801),
        ("low", low, 401),
        ("res", res, 504),
        ("osc", osc, 4096),
    ):
        if len(arr) != expected_n:
            raise AssertionError(f"{name} length {len(arr)} != {expected_n}")
    for name, arr in (("common", common), ("channel", channel), ("low", low)):
        if not np.array_equal(arr, arr[::-1]):
            raise AssertionError(f"{name} FIR is not symmetric")
    common_abs = int(np.sum(np.abs(common)))
    if int(np.max(np.abs(common))) > 32767:
        raise AssertionError("common coefficient bound")
    mix_bound = (common_abs * 1023 + 4096) >> 13
    if mix_bound > 32767:
        raise AssertionError(f"mixer storage bound: {mix_bound}")
    if common_abs * 1023 > 2147483647:
        raise AssertionError("common lane bound")
    for lane in range(8):
        lane_c = channel[lane::8]
        if int(np.max(np.abs(lane_c))) > 32767:
            raise AssertionError("channel coefficient bound")
        if int(np.sum(np.abs(lane_c))) * mix_bound > 2147483647:
            raise AssertionError(f"channel lane {lane} bound")
    if int(np.min(osc)) < -32767 or int(np.max(osc)) > 32767:
        raise AssertionError("oscillator bound")
    b0, b1, a1 = de
    if b0 + b1 + a1 != 131072:
        raise AssertionError(f"de-emphasis DC unity violated: {b0}+{b1}+{a1}")


def pack_coeff_bin(
    common: np.ndarray,
    channel: np.ndarray,
    low: np.ndarray,
    res: np.ndarray,
    de: tuple[int, int, int],
    osc: np.ndarray,
    steps: np.ndarray,
) -> bytes:
    verify_config_bounds(common, channel, low, res, de, osc, steps)
    words: list[int] = []
    for arr in (common, channel, low, res, osc):
        words.extend(int(v) for v in arr)
    b0, b1, a1 = de
    # Pack step[0], step[1] as signed int32 bit patterns matching Config()
    s0 = int(steps[0]) if int(steps[0]) < 0x80000000 else int(steps[0]) - 0x100000000
    s1 = int(steps[1]) if int(steps[1]) < 0x80000000 else int(steps[1]) - 0x100000000
    words.extend([b0, b1, a1, s0, s1])
    assert len(words) == 5908
    return struct.pack(f"<{len(words)}i", *words)


def self_test_pal_fm_decode(
    common: np.ndarray,
    channel: np.ndarray,
    low: np.ndarray,
    res: np.ndarray,
    de: tuple[int, int, int],
    osc: np.ndarray,
    steps: np.ndarray,
) -> dict[str, float]:
    """Synthesize 40 MSPS PAL RF with 50 us pre-emphasized 1 kHz L / 3 kHz R FM carriers + video RF and verify decode."""
    from decoder.fixed_analog_audio import demod, fir, quantize_pcm

    count = 1_200_000  # 30 ms @ 40 MSPS
    t = np.arange(count, dtype=np.float64) / RF_RATE
    # Strong PAL video FM carrier at 7.5 MHz + two PAL analog audio carriers
    rf = 511.5 + 180.0 * np.cos(2.0 * np.pi * 7.5e6 * t)
    tones = [1000.0, 3000.0]
    dev_hz = 25_000.0
    for carrier, f_tone, amp in zip(PAL_CARRIERS_HZ, tones, [45.0, 40.0]):
        # Apply continuous-time 50 us pre-emphasis (H_pre(jw) = (1 + jw*50us)/(1 + jw*5.3us))
        w = 2.0 * np.pi * f_tone
        h_pre = (1.0 + 1j * w * 50e-6) / (1.0 + 1j * w * 5.3e-6)
        pre_mag = abs(h_pre)
        pre_phi = np.angle(h_pre)
        # Instantaneous freq = carrier + dev_hz * pre_mag * cos(w*t + pre_phi)
        # Phase integral = 2*pi*carrier*t + (dev_hz * pre_mag / f_tone) * sin(w*t + pre_phi)
        rf += amp * np.cos(2.0 * np.pi * carrier * t + (dev_hz * pre_mag / f_tone) * np.sin(w * t + pre_phi))

    codes = np.rint(rf).astype(np.int64)
    good = np.ones(count, dtype=bool)
    x, g = fir(2 * codes - 1023, good, common, 5, 13, 18)
    b0, b1, a1 = de
    metrics: dict[str, float] = {}
    for ch_idx, (step, f_tone) in enumerate(zip(steps, tones)):
        phase = (np.arange(len(x), dtype=np.int64) * int(step)) % (2**32)
        idx = phase >> 20
        i_sig, ig = fir((x * osc[idx] + 16384) >> 15, g, channel, 20, 17, 18)
        q_sig, qg = fir((x * (-osc[(idx - 1024) % 4096]) + 16384) >> 15, g, channel, 20, 17, 18)
        d, dg = demod(i_sig, q_sig, ig & qg)
        px = py = 0
        de_out = np.zeros_like(d)
        for n in range(len(d)):
            if not dg[n]:
                px = py = 0
                continue
            val = (b0 * int(d[n]) + b1 * px + a1 * py + 65536) >> 17
            de_out[n] = val
            px = int(d[n])
            py = val
        a_out, ag = fir(quantize_pcm(de_out, 18), dg, low, 8, 11, 24)
        a_out = quantize_pcm(a_out, 18)
        # 50 kHz -> 48 kHz polyphase
        out_vals = []
        out_ok = []
        for m in range((len(a_out) * 24 + 24) // 25):
            pos, ph = divmod(m * 25, 24)
            if pos >= len(a_out):
                break
            indices = pos - np.arange(21)
            inside = indices >= 0
            safe = np.maximum(indices, 0)
            val = (int(np.sum(np.where(inside & ag[safe], a_out[safe], 0) * res[ph + 24 * np.arange(21)])) + (1 << 10)) >> 11
            ok = bool((inside & ag[safe]).all() and -(1 << 23) <= val < (1 << 23))
            out_vals.append(val if ok else 0)
            out_ok.append(ok)
        pcm = np.array(out_vals, dtype=np.float64) * (200_000.0 / 8_388_608.0)
        ok_arr = np.array(out_ok, dtype=bool)
        t_pcm = (np.arange(len(pcm)) * 2500.0 / 3.0 - 29301.0) / RF_RATE
        sel = ok_arr & (t_pcm > 0.008) & (t_pcm < 0.025)
        assert int(sel.sum()) > 600, f"Too few valid PAL PCM frames: {sel.sum()}"
        # Measure recovered desired tone amplitude and adjacent-channel crosstalk
        desired = 2.0 * abs(np.mean(pcm[sel] * np.exp(-2j * np.pi * f_tone * t_pcm[sel])))
        other_f = tones[1 - ch_idx]
        xtalk = 2.0 * abs(np.mean(pcm[sel] * np.exp(-2j * np.pi * other_f * t_pcm[sel])))
        gain_err_pct = abs(desired / dev_hz - 1.0) * 100.0
        xtalk_db = 20.0 * np.log10(max(xtalk, 1e-6) / max(desired, 1e-6))
        metrics[f"ch{ch_idx}_hz"] = round(desired, 2)
        metrics[f"ch{ch_idx}_gain_err_pct"] = round(gain_err_pct, 3)
        metrics[f"ch{ch_idx}_xtalk_db"] = round(xtalk_db, 1)
        assert gain_err_pct < 0.5, f"PAL ch{ch_idx} gain error {gain_err_pct:.3f}% (>0.5%)"
        assert xtalk_db < -60.0, f"PAL ch{ch_idx} crosstalk {xtalk_db:.1f} dB (>-60 dB)"
    return metrics


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=Path(__file__).resolve().parent.parent / "fpga" / "data" / "coeff_pal.bin")
    parser.add_argument("--skip-test", action="store_true")
    args = parser.parse_args()

    common, channel, low, res, de, osc, steps = build_pal_coefficients()
    blob = pack_coeff_bin(common, channel, low, res, de, osc, steps)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_bytes(blob)
    sha = hashlib.sha256(blob).hexdigest()
    print(f"Wrote {args.out} ({len(blob)} bytes, sha256={sha})")
    print(f"  de-emphasis 50 us Q17: b0={de[0]} b1={de[1]} a1={de[2]} (sum={sum(de)})")
    print(f"  PAL NCO steps @ 8 MHz: L=0x{int(steps[0]):08X} ({int(steps[0])*COMMON_RATE/2**32:.2f} Hz), "
          f"R=0x{int(steps[1]):08X} ({int(steps[1])*COMMON_RATE/2**32:.2f} Hz)")
    if not args.skip_test:
        metrics = self_test_pal_fm_decode(common, channel, low, res, de, osc, steps)
        print(f"  self-test PASS: {metrics}")


if __name__ == "__main__":
    main()
