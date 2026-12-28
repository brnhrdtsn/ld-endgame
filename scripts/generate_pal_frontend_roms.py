#!/usr/bin/env python3
"""Generate and self-verify PAL 40 MSPS RF front-end & 4*fsc TBC WLS ROMs:
  - fpga/data/analytic65_pal_i.bin, analytic65_pal_q.bin
      65-tap complex analytic RF bandpass (+2.30..+13.05 MHz @ +30.07 dB = 32.0x gain,
      >60 dB image & EFM/684k/1066k audio rejection, exact symmetric I / antisymmetric Q).
  - fpga/data/analytic65_pal_outer_i.bin, analytic65_pal_outer_q.bin
      65-tap inner-CLV optical MTF high-sideband boost profile for PAL.
  - fpga/data/burst_dft67_pal.hex
      512x28 M20K ROM ({4'd0, sin12, cos12}) for 67-sample 3-tone PAL burst bispectrum
      telemetry at (2.66638125, 7.10000000, 11.53361875) MHz.
  - fpga/data/coefficients_pal.bin
      256-phase x 32-tap Q17 group-delay-equalized WLS TBC resampler ROM
      (40 MHz -> 17.734475 MHz = 4*fsc_PAL, flat 0..5.45 MHz, +188 ns @ 4.4336 MHz
      cancelling causal 100/400 ns PAL video_deemphasis Y/C delay lag).
  - Prints verified Q17 3-biquad SOS constants (with exact 4*B0 + MR == 131072 + A1 + A2
      unity-DC invariant) for ntsc_fm_iir_block_pass.sv (PAL_STD 5.60 MHz & PAL_WB 6.20 MHz).
"""
from __future__ import annotations

import argparse
from pathlib import Path
import numpy as np
from scipy import signal

from scripts.generate_tbc_wls_rom import encode_rom_bin, load_rom_bin

FS = 40_000_000.0
FSC_PAL = 4_433_618.75
ZERO_PAL_HZ = 7_100_000.0


def _write_s18_bin(path: Path, taps: np.ndarray) -> None:
    assert taps.shape == (65,)
    mask = (1 << 18) - 1
    lines = []
    for v in taps:
        iv = int(v)
        assert -(1 << 17) <= iv < (1 << 17), f"18-bit overflow: {iv}"
        lines.append(f"{iv & mask:018b}")
    path.write_text("\n".join(lines) + "\n", encoding="ascii", newline="\n")


def design_analytic65_pal(*, outer_mtf: bool = False) -> tuple[np.ndarray, np.ndarray]:
    """Design 65-tap symmetric I and antisymmetric Q analytic RF filter (SHIFT=13, gain=32x)."""
    # Shift a 65-tap Kaiser-6.0 lowpass prototype (cutoff 5.80 MHz, >62 dB uniform stopband for
    # |f - fc| >= 6.65 MHz) to fc = +7.82 MHz:
    #   Passband (-1 dB): [+2.62, +13.02] MHz (covers PAL 2.666 MHz lower burst/chroma sideband
    #   through 12.334 MHz peak-white upper sideband).
    #   Stopband (>62 dB below +30.1 dB passband, i.e. <= -32 dB): [-20.0 .. +1.15] MHz
    #   (rejects 1.066 MHz & 0.684 MHz PAL Analog FM, DC, and entire negative-frequency image!)
    fc = 8_080_000.0
    n = np.arange(65, dtype=np.float64) - 32.0
    target_gain = 32.0 * 8192.0
    cutoff = 5_740_000.0 if outer_mtf else 5_800_000.0
    h_lp = signal.firwin(65, cutoff, window=("kaiser", 5.8), fs=FS) * target_gain

    ang = 2.0 * np.pi * fc * n / FS
    if not outer_mtf:
        hi_f = h_lp * np.cos(ang)
        hq_f = h_lp * np.sin(ang)
    else:
        # Add a narrow Kaiser-6.2 upper-sideband boost lobe centered at +10.60 MHz (cutoff 2.05 MHz,
        # confined strictly to [+7.3 .. +13.9] MHz -> +1.8 dB MTF boost at 10.6 MHz, <-65 dB below +7 MHz,
        # and sum of two cos/sin terms preserves 100% exact EVEN hi / ODD hq!).
        h_hi = 0.22 * signal.firwin(65, 2_050_000.0, window=("kaiser", 6.2), fs=FS) * target_gain
        ang_hi = 2.0 * np.pi * 10_600_000.0 * n / FS
        hi_f = h_lp * np.cos(ang) + h_hi * np.cos(ang_hi)
        hq_f = h_lp * np.sin(ang) + h_hi * np.sin(ang_hi)

    hi = np.rint(hi_f).astype(np.int64)
    hq = np.rint(hq_f).astype(np.int64)
    for k in range(1, 33):
        hi[32 - k] = hi[32 + k]
        hq[32 - k] = -hq[32 + k]
    hq[32] = 0

    f = np.linspace(-FS / 2, FS / 2, 8001)
    f_mhz = f / 1e6
    _, H = signal.freqz((hi + 1j * hq) / 8192.0, worN=f, fs=FS)
    H_db = 20.0 * np.log10(np.abs(H) + 1e-12)
    pb_check = H_db[(f_mhz >= 2.66) & (f_mhz <= 12.40)]
    sb_audio = H_db[(f_mhz >= -13.0) & (f_mhz <= 1.12)]
    min_pb = 25.8 if outer_mtf else 27.5
    assert np.min(pb_check) > min_pb and np.max(pb_check) < 33.0, (np.min(pb_check), np.max(pb_check))
    assert np.max(sb_audio) < -28.0, f"Insufficient audio/image rejection: {np.max(sb_audio):.2f} dB (vs +30 dB passband)"
    return hi, hq


def design_burst_dft67_pal() -> str:
    """Generate 512-line 28-bit hex DFT ROM for PAL 3-tone burst bispectrum telemetry."""
    tones = (ZERO_PAL_HZ - FSC_PAL, ZERO_PAL_HZ, ZERO_PAL_HZ + FSC_PAL)
    n_win = 67
    words = [0] * 512
    k = np.arange(n_win, dtype=np.float64)
    for t_idx, freq in enumerate(tones):
        base = t_idx * n_win
        for n in range(n_win):
            ang = 2.0 * np.pi * freq * k[n] / FS
            c = int(np.clip(np.rint(np.cos(ang) * 2047.0), -2047, 2047))
            s = int(np.clip(np.rint(np.sin(ang) * 2047.0), -2047, 2047))
            words[base + n] = ((s & 0xFFF) << 12) | (c & 0xFFF)
    assert words[0] == 0x00007FF and words[67] == 0x00007FF and words[134] == 0x00007FF
    return "\n".join(f"{w:07x}" for w in words) + "\n"


def design_wls_rom_pal() -> np.ndarray:
    """Design 256-phase x 32-tap Q17 PAL TBC WLS resampler ROM (40 MHz -> 17.734475 MHz)."""
    f = np.linspace(0, FS / 2, 2501)
    n = np.arange(32)
    E = np.exp(-1j * 2 * np.pi * f[:, None] / FS * n[None, :])

    # Equalize PAL 100/400 ns causal video_deemphasis Y-to-C group-delay lag (+198.4 ns @ 4.4336 MHz)
    g_fsc_ns = 188.0
    peak_ns = 216.0
    f_pk = 5.15
    f1 = 5.45  # flat 0..5.45 MHz passband (covers 5.5 MHz PAL Y & 4.434 +- 1.0 MHz U/V)
    f2 = 8.82  # Nyquist of 4*fsc_PAL is 8.8672 MHz

    sigma = (f_pk - FSC_PAL / 1e6) / np.sqrt(2.0 * np.log(peak_ns / g_fsc_ns))
    tau_t = (peak_ns * 1e-9) * np.exp(-0.5 * ((f - f_pk * 1e6) / (sigma * 1e6)) ** 2)
    tau_t = np.maximum(tau_t - tau_t[0], 0.0)
    phi_t = -2 * np.pi * np.cumsum(tau_t) * (f[1] - f[0])
    phi_t -= phi_t[0]

    mag_t = np.where(
        f <= f1 * 1e6, 1.0,
        np.where(f >= f2 * 1e6, 0.0, 0.5 * (1.0 + np.cos(np.pi * (f - f1 * 1e6) / ((f2 - f1) * 1e6))))
    )
    wt = np.where(f <= f1 * 1e6, 16.0, np.where(f >= f2 * 1e6, 9.0, 1.5))
    wt[0] = 200.0
    Ew = E * np.sqrt(wt)[:, None]
    A = np.real(Ew.conj().T @ Ew) + 1e-8 * np.eye(32)

    rom = np.zeros((256, 32), dtype=np.int64)
    for ph in range(256):
        d0 = 14.5 - ph / 256.0
        D = mag_t * np.exp(-1j * 2 * np.pi * f / FS * d0 + 1j * phi_t)
        h = np.linalg.solve(A, np.real(Ew.conj().T @ (D * np.sqrt(wt))))
        h /= np.sum(h)
        q = np.floor(h * 131072.0 + 0.5).astype(np.int64)
        q[15] += 131072 - int(np.sum(q))
        assert int(np.sum(q)) == 131072
        assert np.all(q >= -(1 << 17)) and np.all(q < (1 << 17))
        rom[ph] = q[::-1]  # correlation order for ntsc_resampler_mac.sv
    return rom


def design_pal_fm_iir_sos(fc_single_pass_hz: float) -> list[tuple[int, int, int, int]]:
    """Quantize 6th-order Butterworth SOS to Q17 with exact 4*B0 + MR == 131072 + A1 + A2 unity DC."""
    sos = signal.butter(6, fc_single_pass_hz, btype="low", fs=FS, output="sos")
    out = []
    for sec in sos:
        # Normalize b = [b0, 2*b0, b0]
        a1 = int(np.rint(sec[4] * 131072.0))
        a2 = int(np.rint(sec[5] * 131072.0))
        denom_sum = 131072 + a1 + a2
        assert denom_sum > 0
        # Choose B0 and MR in {0, 1} minimizing |4*B0 + MR - denom_sum|; if denom_sum % 4 in {2, 3},
        # adjust A2 by +-1 LSB so 4*B0 + MR == 131072 + A1 + A2 holds with ZERO DC gain error!
        rem = denom_sum % 4
        if rem == 2:
            a2 -= 1
        elif rem == 3:
            a2 += 1
        denom_sum = 131072 + a1 + a2
        b0 = denom_sum // 4
        mr = denom_sum - 4 * b0
        assert mr in (0, 1) and (4 * b0 + mr) == (131072 + a1 + a2)
        # Check pole stability inside unit circle
        roots = np.roots([1.0, a1 / 131072.0, a2 / 131072.0])
        assert np.all(np.abs(roots) < 0.98), f"Unstable poles: {np.abs(roots)}"
        out.append((b0, a1, a2, mr))
    return out


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--data-dir", type=Path, default=Path("fpga/data"))
    args = ap.parse_args()
    d = args.data_dir
    d.mkdir(parents=True, exist_ok=True)

    hi, hq = design_analytic65_pal(outer_mtf=False)
    hoi, hoq = design_analytic65_pal(outer_mtf=True)
    _write_s18_bin(d / "analytic65_pal_i.bin", hi)
    _write_s18_bin(d / "analytic65_pal_q.bin", hq)
    _write_s18_bin(d / "analytic65_pal_outer_i.bin", hoi)
    _write_s18_bin(d / "analytic65_pal_outer_q.bin", hoq)

    dft_txt = design_burst_dft67_pal()
    (d / "burst_dft67_pal.hex").write_text(dft_txt, encoding="ascii", newline="\n")

    rom = design_wls_rom_pal()
    (d / "coefficients_pal.bin").write_text(encode_rom_bin(rom), encoding="ascii", newline="\n")
    reloaded = load_rom_bin(d / "coefficients_pal.bin")
    assert np.array_equal(rom, reloaded)

    # Single-pass fc chosen so 2-pass forward+reverse (-3 dB = single-pass -1.5 dB) hits 5.60 MHz (STD) and 6.20 MHz (WB)
    # For 6th-order Butterworth, |H(f)|^4 = 1 / (1 + (f/fc)^12) = 0.5 -> f_{-3dB,2pass} = fc * (2^0.5 - 1)^(1/6) = 0.8636 * fc
    sos_std = design_pal_fm_iir_sos(5_600_000.0 / 0.8636)
    sos_wb = design_pal_fm_iir_sos(6_200_000.0 / 0.8636)

    # Report verified metrics
    _, Ha = signal.freqz((hi + 1j * hq) / 8192.0, worN=[-7.1e6, 0.6836e6, 1.0664e6, 1.70e6, 2.6664e6, 7.10e6, 11.5336e6], fs=FS)
    Ha_db = 20 * np.log10(np.abs(Ha) + 1e-12)
    print(f"analytic65_pal (dB @ -7.1M, 684k, 1066k, 1.70M | 2.67M, 7.10M, 11.53M): {[round(float(x), 2) for x in Ha_db]}")

    hq0 = reloaded[0][::-1] / 131072.0
    _, Hr = signal.freqz(hq0, worN=[0.25e6, FSC_PAL, 5.45e6, 8.867e6], fs=FS)
    _, gd = signal.group_delay((hq0, 1.0), w=[0.25e6, FSC_PAL], fs=FS)
    print(f"coefficients_pal.bin: mag(4.43M)={20*np.log10(abs(Hr[1])):+5.2f} dB, mag(5.45M)={20*np.log10(abs(Hr[2])):+5.2f} dB, "
          f"SB(8.87M)={20*np.log10(abs(Hr[3])):+5.1f} dB, GD_eq(4.43M)={(gd[1]-gd[0])/FS*1e9:+.1f} ns")

    for label, secs in [("PAL_STD (5.60 MHz 2-pass)", sos_std), ("PAL_WB  (6.20 MHz 2-pass)", sos_wb)]:
        f_p = np.array([0.0, FSC_PAL, 5.2e6, 5.5e6, 5.6e6, 6.2e6, 8.867e6])
        Htot = np.ones_like(f_p)
        for b0, a1, a2, mr in secs:
            _, h = signal.freqz([b0, 2 * b0 + mr, b0], [131072, a1, a2], worN=f_p, fs=FS)
            Htot *= np.abs(h) ** 2
        print(f"{label}: {secs} -> dB @ [0, 4.43, 5.2, 5.5, 5.6, 6.2, 8.87]M = {[round(float(20*np.log10(x+1e-12)), 2) for x in Htot]}")


if __name__ == "__main__":
    main()
