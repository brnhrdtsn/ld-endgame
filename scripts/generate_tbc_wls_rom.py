#!/usr/bin/env python3
"""Generate the 256-phase x 32-tap Q17 group-delay-equalized TBC resampler ROM
(fpga/data/coefficients.bin) using smooth-transition frequency-domain WLS.

Design parameters (verified offline on T2 Sarah, Ninja 240M, and Ninja 80M):
  - Sample rate: 40 MHz RF -> 14.31818 MHz (4*fsc) resampler (Nyquist = 7.159 MHz)
  - Base center delay d0 = 14.5 - ph/256 (0.477 ns linearity spread across all 256 phases)
  - Passband: 0..4.1 MHz flat (+0.09..+0.11 dB @ 3.58 MHz, -0.26 dB @ 4.2 MHz)
  - Smooth cosine transition 4.1..7.1 MHz, stopband <= -41.2 dB @ 7.16 MHz
  - Group delay curve: smooth Gaussian bell hitting +131 ns @ 3.58 MHz (+36 ns @ 2.5 MHz,
    +160 ns peak @ 4.30 MHz), aligning Y/C and reducing pre-edge halo with <3.03% pre-shoot.
  - Format: 1024 lines of 144-bit binary (256 phases x 4 beats x 8 signed 18-bit Q17 taps,
    correlation order matching ntsc_resampler_mac.sv).
"""
from pathlib import Path
import argparse
import numpy as np
from scipy import signal

FS = 40_000_000.0


def load_rom_bin(path: Path) -> np.ndarray:
    lines = [l.strip() for l in path.read_text().splitlines() if l.strip()]
    assert len(lines) == 1024, f"Expected 1024 lines, got {len(lines)}"
    rom = np.zeros((256, 32), dtype=np.int64)
    for idx, line in enumerate(lines):
        assert len(line) == 144
        ph, grp = idx >> 2, idx & 3
        val = int(line, 2)
        for i in range(8):
            w = (val >> (i * 18)) & ((1 << 18) - 1)
            if w & (1 << 17):
                w -= (1 << 18)
            rom[ph, grp * 8 + i] = w
    return rom


def encode_rom_bin(rom: np.ndarray) -> str:
    assert rom.shape == (256, 32)
    out_lines = []
    mask18 = (1 << 18) - 1
    for ph in range(256):
        for grp in range(4):
            word = 0
            for i in range(8):
                w = int(rom[ph, grp * 8 + i])
                assert -(1 << 17) <= w < (1 << 17), f"Q17 overflow: {w}"
                word |= (w & mask18) << (i * 18)
            out_lines.append(f"{word:0144b}")
    return "\n".join(out_lines) + "\n"


def design_wls_rom(d0_base=14.5, g358=125.0, peak_ns=160.0, f_pk=4.30, f1=4.1, f2=7.1) -> np.ndarray:
    f = np.linspace(0, FS / 2, 2001)
    n = np.arange(32)
    E = np.exp(-1j * 2 * np.pi * f[:, None] / FS * n[None, :])
    sigma = (f_pk - 3.58) / np.sqrt(2.0 * np.log(peak_ns / g358))
    tau_t = (peak_ns * 1e-9) * np.exp(-0.5 * ((f - f_pk * 1e6) / (sigma * 1e6)) ** 2)
    tau_t = np.maximum(tau_t - tau_t[0], 0.0)
    phi_t = -2 * np.pi * np.cumsum(tau_t) * (f[1] - f[0])
    phi_t -= phi_t[0]

    mag_t = np.where(
        f <= f1 * 1e6, 1.0,
        np.where(f >= f2 * 1e6, 0.0, 0.5 * (1.0 + np.cos(np.pi * (f - f1 * 1e6) / ((f2 - f1) * 1e6))))
    )
    wt = np.where(f <= f1 * 1e6, 15.0, np.where(f >= f2 * 1e6, 8.0, 1.5))
    wt[0] = 200.0
    Ew = E * np.sqrt(wt)[:, None]
    A = np.real(Ew.conj().T @ Ew) + 1e-8 * np.eye(32)

    rom = np.zeros((256, 32), dtype=np.int64)
    for ph in range(256):
        d0 = d0_base - ph / 256.0
        D = mag_t * np.exp(-1j * 2 * np.pi * f / FS * d0 + 1j * phi_t)
        h = np.linalg.solve(A, np.real(Ew.conj().T @ (D * np.sqrt(wt))))
        h /= np.sum(h)
        q = np.floor(h * 131072.0 + 0.5).astype(np.int64)
        q[15] += 131072 - int(np.sum(q))
        assert int(np.sum(q)) == 131072
        assert np.all(q >= -(1 << 17)) and np.all(q < (1 << 17))
        rom[ph] = q[::-1]  # correlation order for ntsc_resampler_mac.sv
    return rom


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", type=Path, default=Path("fpga/data/coefficients.bin"))
    ap.add_argument("--verify-roundtrip", type=Path, default=None)
    args = ap.parse_args()

    if args.verify_roundtrip is not None:
        orig_text = args.verify_roundtrip.read_text().replace("\r\n", "\n")
        if not orig_text.endswith("\n"):
            orig_text += "\n"
        reenc = encode_rom_bin(load_rom_bin(args.verify_roundtrip))
        assert reenc == orig_text, "Round-trip mismatch on existing ROM!"
        print("Round-trip verification PASS (exact match on 1024x144 bits).")

    rom = design_wls_rom()
    txt = encode_rom_bin(rom)
    args.out.write_text(txt, encoding="ascii", newline="\n")
    # Self-verify reload
    reloaded = load_rom_bin(args.out)
    assert np.array_equal(rom, reloaded)
    gd358, sb716 = [], []
    for ph in (0, 64, 128, 192, 255):
        hq = reloaded[ph][::-1] / 131072.0
        _, H = signal.freqz(hq, worN=[3.58e6, 7.16e6], fs=FS)
        _, gd = signal.group_delay((hq, 1.0), w=[0.25e6, 3.58e6], fs=FS)
        gd358.append((gd[1] - gd[0]) / FS * 1e9)
        sb716.append(20 * np.log10(abs(H[1])))
    print(f"Wrote {args.out}: 1024x144 bits, GD@3.58M=[{min(gd358):+.1f},{max(gd358):+.1f}] ns, SB@7.16M={max(sb716):.1f} dB")


if __name__ == "__main__":
    main()
