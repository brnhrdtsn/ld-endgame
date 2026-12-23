#!/usr/bin/env python3
"""Pure-Python Phase 1 A1 Color-Burst 3-Tone Blind RF Dispersion & MTF Equalizer Solver.

Computes 7-tap complex Q14 equalizer weights for `ntsc_rf_eq7.sv` directly from
open-loop 256-burst pre-EQ bispectrum telemetry exposed by `ntsc_rf_burst_telemetry.sv`
via sysfs `video_rf_eq`. Zero external dependencies (stdlib math/cmath only) so it runs
natively on the DE25-Nano HPS.
"""

from __future__ import annotations

import cmath
import math
from dataclasses import dataclass
from typing import List, Optional, Sequence, Tuple

FS_HZ = 40_000_000.0
FSC_HZ = 315_000_000.0 / 88.0  # 3.5795454545... MHz
F0_HZ = 8_100_000.0            # NTSC blanking FM carrier

IDENTITY_TAPS_Q14: Tuple[int, ...] = (
    0, 0,
    0, 0,
    0, 0,
    16384, 0,
    0, 0,
    0, 0,
    0, 0,
)


@dataclass(frozen=True)
class RfEqTelemetry:
    req: int
    applied: int
    seq: int
    p_m1: int
    p_0: int
    p_p1: int
    b_re: int
    b_im: int
    valid: bool
    rho_db: float
    dphi_deg: float
    coherence: float


def parse_video_rf_eq_sysfs(text: str) -> RfEqTelemetry:
    """Parse `req app seq p_m1 p_0 p_p1 b_re b_im` from sysfs `video_rf_eq`."""
    parts = text.strip().split()
    if len(parts) != 8:
        raise ValueError(f"Expected 8 fields in video_rf_eq, got {len(parts)}: {text!r}")
    req, app, seq, p_m1, p_0, p_p1, b_re, b_im = (int(x, 10) for x in parts)
    b_mag = math.hypot(float(b_re), float(b_im))
    # Burst lock / signal validity check:
    # - seq > 0 (at least one 256-burst batch completed)
    # - meaningful carrier & lower sideband power (rejects no-signal / monochrome)
    # - upper sideband > 0 and bispectrum coherent (coherence >= 0.08)
    valid = (seq > 0) and (p_0 >= 1000) and (p_m1 >= 200) and (p_p1 >= 10) and (b_mag >= 10.0)
    if valid:
        rho_db = 10.0 * math.log10(float(p_p1) / float(p_m1))
        dphi_deg = math.degrees(math.atan2(float(b_im), float(b_re)))
        # Exact bispectrum coherence normalized against ntsc_rf_burst_telemetry.sv shifts:
        #   p_0  = sum(|J_0|^2 >> 4)              -> |J_0|^2 = p_0 / 16 (over 256 bursts)
        #   p_m1 = sum(|J_-1|^2 >> 2), p_p1 = sum(|J_+1|^2 >> 2)
        #   B    = sum(-J_+1 * J_-1 * (J_0^*)^2 >> 22)
        # For a 100%-coherent burst: |B| / sqrt(p_m1 * p_p1) == |J_0|^2 / 2^20 == p_0 / 2^24.
        denom = math.sqrt(float(p_m1) * float(p_p1))
        b_ideal = denom * (float(p_0) / 16_777_216.0)
        coherence = min(1.0, b_mag / max(b_ideal, 1.0))
        if coherence < 0.08:
            valid = False
    else:
        rho_db = 0.0
        dphi_deg = 0.0
        coherence = 0.0
    return RfEqTelemetry(
        req=req,
        applied=app,
        seq=seq,
        p_m1=p_m1,
        p_0=p_0,
        p_p1=p_p1,
        b_re=b_re,
        b_im=b_im,
        valid=valid,
        rho_db=rho_db,
        dphi_deg=dphi_deg,
        coherence=coherence,
    )


def _solve_complex_linear_system(
    a_in: Sequence[Sequence[complex]], b_in: Sequence[complex]
) -> List[complex]:
    """Solve A x = b for small N x N complex system via Gaussian elimination with partial pivoting."""
    n = len(b_in)
    a = [list(row) for row in a_in]
    b = list(b_in)
    for col in range(n):
        piv = max(range(col, n), key=lambda r: abs(a[r][col]))
        if abs(a[piv][col]) < 1e-15:
            raise ValueError("Singular matrix in RF-EQ WLS solver")
        if piv != col:
            a[col], a[piv] = a[piv], a[col]
            b[col], b[piv] = b[piv], b[col]
        diag = a[col][col]
        for row in range(col + 1, n):
            factor = a[row][col] / diag
            if factor == 0j:
                continue
            a[row][col] = 0j
            for k in range(col + 1, n):
                a[row][k] -= factor * a[col][k]
            b[row] -= factor * b[col]
    x = [0j] * n
    for row in range(n - 1, -1, -1):
        s = b[row]
        for k in range(row + 1, n):
            s -= a[row][k] * x[k]
        x[row] = s / a[row][row]
    return x


def eval_fir_response(taps: Sequence[complex], freq_hz: float, fs_hz: float = FS_HZ) -> complex:
    """Evaluate 7-tap complex FIR response relative to center tap (k=3)."""
    center = len(taps) // 2
    acc = 0j
    w0 = -2.0 * math.pi * freq_hz / fs_hz
    for k, h in enumerate(taps):
        acc += h * cmath.exp(1j * w0 * (k - center))
    return acc


def design_rf_eq7_taps(
    rho_db: float,
    dphi_deg: float,
    *,
    phase_gain: float = 0.88,
    mtf_gain: float = 0.40,
    max_mtf_boost_db: float = 3.8,
    max_dphi_deg: float = 70.0,
    ridge: float = 1e-3,
) -> Tuple[int, ...]:
    """Design 7-tap complex Q14 equalizer compensating measured RF dispersion & MTF rolloff.

    Returns 14 signed int16 values: (r0, i0, r1, i1, ..., r6, i6) in Q14 (16384 = 1.0).
    """
    dphi_clamped_deg = max(-max_dphi_deg, min(max_dphi_deg, float(dphi_deg)))
    dphi_rad = math.radians(dphi_clamped_deg)

    # Quadratic all-pass phase curvature cancelling measured dispersion dPhi at +/- fsc
    c2 = -phase_gain * dphi_rad / (2.0 * (FSC_HZ ** 2))

    # Bounded linear-phase MTF slope (boosts upper sideband only when rho_db < 0)
    slope_db_hz = 0.0
    if mtf_gain > 0.0 and rho_db < 0.0:
        slope_db_hz = min(-mtf_gain * rho_db / (2.0 * FSC_HZ), max_mtf_boost_db / (2.0 * FSC_HZ))

    if abs(c2) < 1e-18 and slope_db_hz <= 0.0:
        return IDENTITY_TAPS_Q14

    n_taps = 7
    center = n_taps // 2
    mat = [[0j for _ in range(n_taps)] for _ in range(n_taps)]
    rhs = [0j for _ in range(n_taps)]

    # Build 65-point passband grid [3.8..13.2 MHz]
    grid: List[Tuple[float, float]] = []
    n_pass = 65
    f_lo, f_hi = 3_800_000.0, 13_200_000.0
    w_sum = 0.0
    for idx in range(n_pass):
        f = f_lo + (f_hi - f_lo) * (idx / (n_pass - 1))
        # Higher weight across primary NTSC video FM band [4.3..12.6 MHz]
        w = 1.0 if 4_300_000.0 <= f <= 12_600_000.0 else 0.35
        grid.append((f, w))
        w_sum += w

    for f, weight in grid:
        df = f - F0_HZ
        phase = c2 * (df * df)
        df_c = max(-4_000_000.0, min(4_800_000.0, df))
        mag = 10.0 ** ((slope_db_hz * df_c) / 20.0) if slope_db_hz > 0.0 else 1.0
        target = mag * cmath.exp(1j * phase)
        basis = [cmath.exp(-1j * 2.0 * math.pi * f * (k - center) / FS_HZ) for k in range(n_taps)]
        for r in range(n_taps):
            br_conj = basis[r].conjugate() * weight
            rhs[r] += br_conj * target
            for c in range(n_taps):
                mat[r][c] += br_conj * basis[c]

    # Normalized minimum-norm Tikhonov regularization keeps out-of-band gain strictly passive
    lam = ridge * w_sum
    for k in range(n_taps):
        mat[k][k] += lam

    taps = _solve_complex_linear_system(mat, rhs)

    # Normalize exact unity gain & zero phase at carrier f0 = 8.10 MHz
    h_f0 = eval_fir_response(taps, F0_HZ)
    if abs(h_f0) > 1e-6:
        taps = [h / h_f0 for h in taps]

    # Safety clamp: keep total L1 norm bounded so 14-bit analytic output never clips
    l1_norm = sum(abs(h) for h in taps)
    if l1_norm > 2.6:
        scale = 2.6 / l1_norm
        taps = [h * scale for h in taps]

    q14: List[int] = []
    for h in taps:
        re_i = max(-32767, min(32767, int(round(h.real * 16384.0))))
        im_i = max(-32767, min(32767, int(round(h.imag * 16384.0))))
        q14.extend((re_i, im_i))
    return tuple(q14)


def format_apply_cmd(taps_q14: Sequence[int]) -> str:
    if len(taps_q14) != 14:
        raise ValueError(f"Expected 14 Q14 integers, got {len(taps_q14)}")
    return "apply " + " ".join(str(int(v)) for v in taps_q14)


def rho_db_to_b5_slope(rho_db: float) -> int:
    """Map measured burst upper/lower sideband ratio rho_db to B5 f^2-Wiener slope (1..12)."""
    if not math.isfinite(rho_db) or rho_db >= 0.0:
        return 1
    return max(1, min(12, int(round(-rho_db * 0.5))))


class RfEqAutoController:
    """Stateful open-loop Auto-EQ controller with EMA smoothing & deadband hysteresis.

    Because telemetry taps the raw analytic RF BEFORE `ntsc_rf_eq7`, the loop is
    unconditionally stable (zero feedback oscillation). EMA smoothing + hysteresis
    prevent needless CSR commits during normal playback while tracking disc/CLV
    radius drift smoothly.
    """

    def __init__(
        self,
        *,
        ema_alpha: float = 0.35,
        rho_hyst_db: float = 0.6,
        dphi_hyst_deg: float = 2.0,
        loss_timeout_polls: int = 4,
    ) -> None:
        self.ema_alpha = ema_alpha
        self.rho_hyst_db = rho_hyst_db
        self.dphi_hyst_deg = dphi_hyst_deg
        self.loss_timeout_polls = loss_timeout_polls
        self.reset()

    def reset(self) -> None:
        self._last_seq: Optional[int] = None
        self._ema_rho: Optional[float] = None
        self._ema_dphi: Optional[float] = None
        self._applied_rho: Optional[float] = None
        self._applied_dphi: Optional[float] = None
        self._stale_polls: int = 0
        self._active: bool = False
        self.last_taps_q14: Tuple[int, ...] = IDENTITY_TAPS_Q14

    @property
    def locked(self) -> bool:
        return self._active

    @property
    def smoothed_rho_db(self) -> Optional[float]:
        return self._ema_rho

    @property
    def smoothed_dphi_deg(self) -> Optional[float]:
        return self._ema_dphi

    def step(self, tel: RfEqTelemetry) -> Optional[str]:
        """Process one telemetry sample; returns sysfs write command or None if no update needed."""
        # Detect FPGA video pipeline reset (new stream / disc change resets snap_seq & eq7 taps to identity),
        # while allowing normal 16-bit counter wraparound (65535 -> 0) without clearing EMA history.
        wrapped_forward = (
            self._last_seq is not None and self._last_seq >= 65000 and tel.seq < 500
        )
        if (self._last_seq is not None and tel.seq < self._last_seq and not wrapped_forward) or (
            self._active and tel.applied == 0 and tel.seq != self._last_seq
        ):
            self._active = False
            self._applied_rho = None
            self._applied_dphi = None
            self._ema_rho = None
            self._ema_dphi = None
            self._last_seq = None
            self.last_taps_q14 = IDENTITY_TAPS_Q14

        new_batch = (self._last_seq is None) or (tel.seq != self._last_seq)
        if not tel.valid or not new_batch:
            self._stale_polls += 1
            if not tel.valid and self._active and self._stale_polls >= self.loss_timeout_polls:
                self._active = False
                self._applied_rho = None
                self._applied_dphi = None
                self._ema_rho = None
                self._ema_dphi = None
                self.last_taps_q14 = IDENTITY_TAPS_Q14
                return "0"
            return None

        self._last_seq = tel.seq
        self._stale_polls = 0

        if self._ema_rho is None or self._ema_dphi is None:
            self._ema_rho = tel.rho_db
            self._ema_dphi = tel.dphi_deg
        else:
            a = self.ema_alpha
            self._ema_rho = (1.0 - a) * self._ema_rho + a * tel.rho_db
            # Circular-safe angle smoothing across +/-180 deg boundary
            diff = ((tel.dphi_deg - self._ema_dphi + 180.0) % 360.0) - 180.0
            self._ema_dphi = ((self._ema_dphi + a * diff + 180.0) % 360.0) - 180.0

        # Skip tiny near-ideal channel (< 1.5 deg AND > -0.8 dB) -> keep identity bypass
        if (not self._active) and abs(self._ema_dphi) < 1.5 and self._ema_rho > -0.8:
            return None

        need_update = (
            (not self._active)
            or (self._applied_rho is None)
            or (self._applied_dphi is None)
            or (abs(self._ema_rho - self._applied_rho) >= self.rho_hyst_db)
            or (abs(self._ema_dphi - self._applied_dphi) >= self.dphi_hyst_deg)
        )
        if not need_update:
            return None

        taps = design_rf_eq7_taps(self._ema_rho, self._ema_dphi)
        self.last_taps_q14 = taps
        self._applied_rho = self._ema_rho
        self._applied_dphi = self._ema_dphi
        self._active = True
        return format_apply_cmd(taps)
