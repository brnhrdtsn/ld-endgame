"""Live 40 MSPS RF Diagnostics Workbench (RF Spectrum, Line Waveform, Chroma Vectorscope).

Calls the compiled native C99 routines inside `librf_std_detect.so` (~50-80 ms on ARM64)
on a short non-intrusive `/dev/endgame-rf-capture` snapshot (~3.3 ms = ~51 lines).
"""
from __future__ import annotations

import ctypes
import time

from hps.rf_standard_detect import (
    RF_CAPTURE_DEVICE,
    STD_NAMES,
    _RfStdResult,
    _load_native,
    _result_to_dict,
    capture_ldrf_blocks,
)

RF_DIAG_SPEC_BINS = 256
RF_DIAG_WAVE_BINS = 320
RF_DIAG_VEC_GRID = 64

STD_HINT_MAP = {
    None: 0,
    "": 0,
    "auto": 0,
    "ntsc": 1,
    "direct480": 1,
    "pal": 2,
}


class _RfDiagResult(ctypes.Structure):
    _fields_ = [
        ("std", _RfStdResult),
        ("active_std", ctypes.c_int),
        ("lines_aligned", ctypes.c_int),
        ("line_us", ctypes.c_float),
        ("spec_max_mhz", ctypes.c_float),
        ("noise_floor_db", ctypes.c_float),
        ("video_peak_db", ctypes.c_float),
        ("video_cnr_db", ctypes.c_float),
        ("rf_mtf_tilt_db", ctypes.c_float),
        ("efm_db", ctypes.c_float),
        ("efm_snr_db", ctypes.c_float),
        ("aud_l_db", ctypes.c_float),
        ("aud_r_db", ctypes.c_float),
        ("ac3_snr_db", ctypes.c_float),
        ("sync_tip_ire", ctypes.c_float),
        ("blank_ire", ctypes.c_float),
        ("pedestal_ire", ctypes.c_float),
        ("white_peak_ire", ctypes.c_float),
        ("burst_pp_ire", ctypes.c_float),
        ("chroma_peak_pct", ctypes.c_float),
        ("dropout_pct", ctypes.c_float),
        ("pal_v_balance_deg", ctypes.c_float),
        ("burst_locked", ctypes.c_int),
        ("spec_db", ctypes.c_float * RF_DIAG_SPEC_BINS),
        ("wave_min", ctypes.c_float * RF_DIAG_WAVE_BINS),
        ("wave_mean", ctypes.c_float * RF_DIAG_WAVE_BINS),
        ("wave_max", ctypes.c_float * RF_DIAG_WAVE_BINS),
        ("vec_grid", ctypes.c_uint16 * (RF_DIAG_VEC_GRID * RF_DIAG_VEC_GRID)),
        ("vec_max", ctypes.c_uint16),
        ("adc_min", ctypes.c_int),
        ("adc_max", ctypes.c_int),
        ("adc_fill_pct", ctypes.c_float),
        ("adc_clip_pct", ctypes.c_float),
    ]


_DIAG_BOUND = False


def _get_diag_lib():
    global _DIAG_BOUND
    lib = _load_native()
    if lib is None:
        return None
    if not _DIAG_BOUND:
        try:
            lib.rf_diag_analyze_u16.argtypes = [
                ctypes.POINTER(ctypes.c_uint16), ctypes.c_size_t, ctypes.c_int, ctypes.POINTER(_RfDiagResult)
            ]
            lib.rf_diag_analyze_u16.restype = ctypes.c_int
            lib.rf_diag_analyze_ldrf.argtypes = [
                ctypes.c_char_p, ctypes.c_size_t, ctypes.c_int, ctypes.POINTER(_RfDiagResult)
            ]
            lib.rf_diag_analyze_ldrf.restype = ctypes.c_int
            lib.rf_diag_analyze_lds10.argtypes = [
                ctypes.c_char_p, ctypes.c_size_t, ctypes.c_int, ctypes.POINTER(_RfDiagResult)
            ]
            lib.rf_diag_analyze_lds10.restype = ctypes.c_int
            _DIAG_BOUND = True
        except AttributeError:
            return None
    return lib


def build_rf_advisor(active_std: str, metrics: dict) -> list[dict]:
    """Return plain-English calibration & LaserDisc RF health advisor notes."""
    notes: list[dict] = []
    adc_min = int(metrics.get("adc_min", 0))
    adc_max = int(metrics.get("adc_max", 0))
    fill = float(metrics.get("adc_fill_pct", 0.0))
    clip = float(metrics.get("adc_clip_pct", 0.0))
    cnr = float(metrics.get("video_cnr_db", 0.0))
    tilt = float(metrics.get("rf_mtf_tilt_db", 0.0))
    drop = float(metrics.get("dropout_pct", 0.0))
    vbal = float(metrics.get("pal_v_balance_deg", 0.0))
    burst_locked = bool(metrics.get("burst_locked", False))

    if clip >= 0.05:
        notes.append({"level": "crit", "text": f"ADC clipping ({clip:.2f}%) — lower Domesday RF gain"})
    if active_std == "none":
        notes.append({"level": "muted", "text": f"No RF carrier locked (ADC {adc_min}–{adc_max}, {fill:.0f}% FS)"})
        return notes

    if clip < 0.05:
        if fill < 25.0:
            notes.append({"level": "warn", "text": f"Low ADC swing ({fill:.0f}% FS) — raise RF gain toward 55–85%"})
        elif fill > 92.0:
            notes.append({"level": "warn", "text": f"Near ADC ceiling ({fill:.0f}% FS) — watch for peak clipping"})
        else:
            notes.append({"level": "ok", "text": f"ADC headroom optimal ({fill:.0f}% FS, 0% clip)"})

    if cnr < 35.0:
        notes.append({"level": "warn", "text": f"Weak RF carrier ({cnr:.1f} dB CNR) — check player optics/cable"})
    elif cnr >= 45.0:
        notes.append({"level": "ok", "text": f"Strong RF carrier ({cnr:.1f} dB CNR)"})

    if tilt <= -14.0:
        notes.append({"level": "warn", "text": f"Steep RF roll-off ({tilt:.1f} dB) — try Outer CLV MTF + RF Auto-EQ"})
    if drop >= 0.5:
        notes.append({"level": "warn", "text": f"Elevated dropouts ({drop:.2f}%) — Heavy Rot DOC recommended"})
    if active_std == "pal" and vbal > 6.0:
        notes.append({"level": "warn", "text": f"PAL V-switch imbalance ({vbal:.1f}°)"})
    if not burst_locked:
        notes.append({"level": "muted", "text": "No color burst locked (B&W disc or weak chroma)"})
    return notes


def _diag_to_dict(r: _RfDiagResult, elapsed_ms: float) -> dict:
    vec_pts: list[list[int]] = []
    if r.vec_max > 0:
        grid = r.vec_grid
        for gy in range(RF_DIAG_VEC_GRID):
            row_off = gy * RF_DIAG_VEC_GRID
            for gx in range(RF_DIAG_VEC_GRID):
                v = int(grid[row_off + gx])
                if v > 0:
                    vec_pts.append([gx, gy, v])

    active_std = STD_NAMES.get(int(r.active_std), "none")
    metrics = {
        "rms": round(float(r.std.rms), 2),
        "adc_min": int(r.adc_min),
        "adc_max": int(r.adc_max),
        "adc_fill_pct": round(float(r.adc_fill_pct), 1),
        "adc_clip_pct": round(float(r.adc_clip_pct), 3),
        "noise_floor_db": round(float(r.noise_floor_db), 1),
        "video_peak_db": round(float(r.video_peak_db), 1),
        "video_cnr_db": round(float(r.video_cnr_db), 1),
        "rf_mtf_tilt_db": round(float(r.rf_mtf_tilt_db), 1),
        "efm_db": round(float(r.efm_db), 1),
        "efm_snr_db": round(float(r.efm_snr_db), 1),
        "aud_l_db": round(float(r.aud_l_db), 1),
        "aud_r_db": round(float(r.aud_r_db), 1),
        "ac3_snr_db": round(float(r.ac3_snr_db), 1),
        "sync_tip_ire": round(float(r.sync_tip_ire), 1),
        "blank_ire": round(float(r.blank_ire), 1),
        "pedestal_ire": round(float(r.pedestal_ire), 1),
        "white_peak_ire": round(float(r.white_peak_ire), 1),
        "burst_pp_ire": round(float(r.burst_pp_ire), 1),
        "chroma_peak_pct": round(float(r.chroma_peak_pct), 1),
        "dropout_pct": round(float(r.dropout_pct), 2),
        "pal_v_balance_deg": round(float(r.pal_v_balance_deg), 1),
        "burst_locked": bool(r.burst_locked),
    }

    return {
        "available": True,
        "ts": round(time.time(), 3),
        "elapsed_ms": round(elapsed_ms, 1),
        "standard": STD_NAMES.get(int(r.std.standard), "unknown"),
        "active_std": active_std,
        "lines_aligned": int(r.lines_aligned),
        "line_us": round(float(r.line_us), 3),
        "spec_max_mhz": round(float(r.spec_max_mhz), 2),
        "std": _result_to_dict(r.std),
        "metrics": metrics,
        "advisor": build_rf_advisor(active_std, metrics),
        "spec_db": [round(float(r.spec_db[i]), 1) for i in range(RF_DIAG_SPEC_BINS)],
        "wave_min": [round(float(r.wave_min[i]), 1) for i in range(RF_DIAG_WAVE_BINS)],
        "wave_mean": [round(float(r.wave_mean[i]), 1) for i in range(RF_DIAG_WAVE_BINS)],
        "wave_max": [round(float(r.wave_max[i]), 1) for i in range(RF_DIAG_WAVE_BINS)],
        "vec_grid_size": RF_DIAG_VEC_GRID,
        "vec_range_ire": 65.0,
        "vec_max": int(r.vec_max),
        "vec_pts": vec_pts,
    }


def _hint_code(std_hint: str | None) -> int:
    if isinstance(std_hint, str):
        return STD_HINT_MAP.get(std_hint.lower().strip(), 0)
    return 0


def analyze_rf_diag_u16(samples, *, std_hint: str | None = "auto") -> dict | None:
    lib = _get_diag_lib()
    if lib is None:
        return None
    n = len(samples)
    arr = (ctypes.c_uint16 * n)(*(int(s) & 0x3FF for s in samples))
    res = _RfDiagResult()
    t0 = time.monotonic()
    rc = lib.rf_diag_analyze_u16(arr, n, _hint_code(std_hint), ctypes.byref(res))
    if rc != 0:
        return None
    return _diag_to_dict(res, (time.monotonic() - t0) * 1000.0)


def analyze_rf_diag_ldrf(raw_ldrf: bytes, *, std_hint: str | None = "auto") -> dict | None:
    lib = _get_diag_lib()
    if lib is None or not raw_ldrf:
        return None
    res = _RfDiagResult()
    t0 = time.monotonic()
    rc = lib.rf_diag_analyze_ldrf(raw_ldrf, len(raw_ldrf), _hint_code(std_hint), ctypes.byref(res))
    if rc != 0:
        return None
    return _diag_to_dict(res, (time.monotonic() - t0) * 1000.0)


def analyze_rf_diag_lds10(packed: bytes, *, std_hint: str | None = "auto") -> dict | None:
    lib = _get_diag_lib()
    if lib is None or not packed:
        return None
    res = _RfDiagResult()
    t0 = time.monotonic()
    rc = lib.rf_diag_analyze_lds10(packed, len(packed), _hint_code(std_hint), ctypes.byref(res))
    if rc != 0:
        return None
    return _diag_to_dict(res, (time.monotonic() - t0) * 1000.0)


def capture_live_rf_diagnostics(
    *,
    std_hint: str | None = "auto",
    device: str = RF_CAPTURE_DEVICE,
) -> dict | None:
    """Capture ~5 ms (2 DMA blocks = ~130K samples) non-intrusively and analyze all 3 scopes."""
    if _get_diag_lib() is None:
        return None
    raw = capture_ldrf_blocks(device, max_blocks=2, duration_ms=5.5)
    if not raw:
        return None
    return analyze_rf_diag_ldrf(raw, std_hint=std_hint)
