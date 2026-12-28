#!/usr/bin/env python3
"""Deterministic generator for fpga/data/scale_h_480.hex.

Phases 0..32:  Exact 33-phase Q12 Lanczos-2 horizontal resampler for 4*fsc -> 13.5 MHz
               Rec.601 (exact rational ratio 35/33, centered fractional offsets
               f(k) = (2*k + 1) / 66 for k = 0..32, mirror-symmetric across k <-> 32-k,
               with exact partition of unity c0 + c1 + c2 + c3 == 4096).
Phase 33:      Identity [c0, c1, c2, c3] = [0, 4096, 0, 0] for 1:1 Raw 4fsc passthrough.
Phases 34..63: Zero padding (64 x 52-bit hex entries -> packed 64 x 39-bit single M20K).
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
        taps = (c0, c1, c2, c3)
    else:
        rev = quantize_phase_q12(1.0 - frac)
        taps = (rev[3], rev[2], rev[1], rev[0])
    assert sum(taps) == 4096
    return taps


def pack52(c0: int, c1: int, c2: int, c3: int) -> str:
    vals = [(c & 0x1FFF) for c in (c0, c1, c2, c3)]
    word = vals[0] | (vals[1] << 13) | (vals[2] << 26) | (vals[3] << 39)
    return f"{word:013x}"


def generate_lines() -> list[str]:
    lines: list[str] = []
    phases = [quantize_phase_q12((2 * k + 1) / 66.0) for k in range(33)]
    for k in range(33):
        assert phases[k] == tuple(reversed(phases[32 - k])), f"Symmetry broken at k={k}"
        lines.append(pack52(*phases[k]))
    # Phase 33: 1:1 Raw 4fsc identity tap (c1 = +4096)
    lines.append(pack52(0, 4096, 0, 0))
    while len(lines) < 64:
        lines.append(f"{0:013x}")
    return lines


def main() -> None:
    out_path = Path(__file__).resolve().parents[1] / "fpga" / "data" / "scale_h_480.hex"
    out_path.write_text("\n".join(generate_lines()) + "\n", encoding="utf-8", newline="\n")
    print(f"Wrote {out_path} (64 entries)")


if __name__ == "__main__":
    main()
