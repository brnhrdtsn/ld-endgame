#!/usr/bin/env python3
"""Deterministic generator for fpga/data/scale_h_pal720.hex (PAL Direct720 scaler).

Maps ITU-R BT.1700 52.000 us active PAL video (922.1927 4*fsc pixels @ 17.734475 MHz)
inside the 928-pixel PAL frame store to 1280x720p50 (VIC 19):
  - 4:3 Pillarbox (960 px):  step = 244 / 254 (960 * 244/254 = 922.2047 px, +13 ppm!)
  - 16:9 Full-Width (1280 px): step = 183 / 254 (1280 * 183/254 = 922.2047 px, +13 ppm!)

Both 4:3 and 16:9 share the exact same 254-phase Q12 Lanczos-2 table (phases 0..253,
centered fractional offsets f(k) = (2*k + 1) / 508, mirror-symmetric across k <-> 253-k,
with exact partition of unity c0 + c1 + c2 + c3 == 4096).
"""
from __future__ import annotations

import math
from pathlib import Path


def lanczos2(x: float) -> float:
    ax = abs(x)
    if ax < 1e-12:
        return 1.0
    if ax >= 2.0:
        return 0.0
    px = math.pi * x
    return (math.sin(px) / px) * (math.sin(px * 0.5) / (px * 0.5))


def quantize_phase_q12(frac: float) -> tuple[int, int, int, int]:
    if abs(frac) < 1e-12:
        # Signed 13-bit Q12 tap max is +4095; symmetric [1, 4094, 1, 0] keeps
        # exact partition of unity (4096) and zero vertical/horizontal phase shift.
        return (1, 4094, 1, 0)
    w = [
        lanczos2(1.0 + frac),
        lanczos2(frac),
        lanczos2(1.0 - frac),
        lanczos2(2.0 - frac),
    ]
    s = sum(w)
    if abs(frac - 0.5) < 1e-12:
        c0 = int(round(w[0] / s * 4096.0))
        c1 = 2048 - c0
        taps = (c0, c1, c1, c0)
    elif frac < 0.5:
        c0 = int(round(w[0] / s * 4096.0))
        c2 = int(round(w[2] / s * 4096.0))
        c3 = int(round(w[3] / s * 4096.0))
        c1 = 4096 - c0 - c2 - c3
        if c1 > 4095:
            # Clamp to signed 13-bit max (+4095) while preserving sum == 4096.
            c0 += c1 - 4095
            c1 = 4095
        taps = (c0, c1, c2, c3)
    else:
        rev = quantize_phase_q12(1.0 - frac)
        taps = (rev[3], rev[2], rev[1], rev[0])
    assert sum(taps) == 4096
    assert all(-4096 <= c <= 4095 for c in taps), f"Signed 13-bit tap overflow: {taps}"
    return taps


def pack52(c0: int, c1: int, c2: int, c3: int) -> str:
    vals = [(c & 0x1FFF) for c in (c0, c1, c2, c3)]
    word = vals[0] | (vals[1] << 13) | (vals[2] << 26) | (vals[3] << 39)
    return f"{word:013x}"


def generate_lines() -> list[str]:
    lines: list[str] = []
    phases = [quantize_phase_q12((2 * k + 1) / 508.0) for k in range(254)]
    for k in range(254):
        assert phases[k] == tuple(reversed(phases[253 - k])), f"Symmetry broken at k={k}"
        lines.append(pack52(*phases[k]))
    while len(lines) < 256:
        lines.append(f"{0:013x}")
    return lines


def print_vertical_luts() -> None:
    print("PAL 576->720 (4:5) 5-phase vertical Q12 Lanczos-2:")
    for ph, frac in enumerate([0.9, 0.7, 0.5, 0.3, 0.1]):
        t = quantize_phase_q12(frac)
        print(f"  ph={ph} (frac={frac:.1f}): 52'h{pack52(*t)} // {list(t)}")
    print("PAL 432->720 (3:5 Letterbox) 5-phase vertical Q12 Lanczos-2:")
    for ph, frac in enumerate([0.8, 0.4, 0.0, 0.6, 0.2]):
        t = quantize_phase_q12(frac)
        print(f"  ph={ph} (frac={frac:.1f}): 52'h{pack52(*t)} // {list(t)}")


def main() -> None:
    out_path = Path(__file__).resolve().parents[1] / "fpga" / "data" / "scale_h_pal720.hex"
    out_path.write_text("\n".join(generate_lines()) + "\n", encoding="utf-8", newline="\n")
    print(f"Wrote {out_path} (256 entries)")
    print_vertical_luts()


if __name__ == "__main__":
    main()
