"""Offline HDMI picture-quality, motion, IVTC, BWDIF, and DNR metrics.

Pure-Python + NumPy + Pillow analyzer used by scripts/run_hdmi_pq_regression.py
and verified by scripts/test_hdmi_pq_metrics.py.
"""

from __future__ import annotations

import json
import math
import subprocess
from pathlib import Path
from typing import Any, Callable, Dict, Iterable, Iterator, List, Optional, Sequence, Tuple

import numpy as np
from PIL import Image, ImageDraw

FRAME_W = 1280
FRAME_H = 720
FRAME_BYTES = FRAME_W * FRAME_H * 3

# Default active regions (y0, y1, x0, x1) inside 1280x720 4:3 pillarboxed HDMI.
ROI_43_ACTIVE = (80, 640, 200, 1080)
ROI_T2_SCOPE = (180, 540, 200, 1080)


def rgb_to_y(rgb: np.ndarray) -> np.ndarray:
    """Convert uint8/float32 (H, W, 3) RGB to float32 BT.601 luma Y."""
    arr = rgb.astype(np.float32, copy=False)
    return 0.299 * arr[:, :, 0] + 0.587 * arr[:, :, 1] + 0.114 * arr[:, :, 2]


def load_rgb_image(path: Path) -> np.ndarray:
    """Load an image file as float32 (H, W, 3) RGB."""
    with Image.open(path) as im:
        return np.asarray(im.convert("RGB"), dtype=np.float32)


def probe_video_stream(video_path: Path) -> Dict[str, Any]:
    """Return width, height, r_frame_rate, and duration from ffprobe."""
    cmd = [
        "ffprobe",
        "-v",
        "error",
        "-select_streams",
        "v:0",
        "-show_entries",
        "format=duration,size:stream=codec_name,width,height,r_frame_rate,avg_frame_rate",
        "-of",
        "json",
        str(video_path),
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True, check=True, timeout=20)
    info = json.loads(proc.stdout)
    stream = info["streams"][0]
    fmt = info.get("format", {})
    return {
        "codec_name": stream.get("codec_name", ""),
        "width": int(stream["width"]),
        "height": int(stream["height"]),
        "r_frame_rate": stream.get("r_frame_rate", ""),
        "avg_frame_rate": stream.get("avg_frame_rate", ""),
        "duration_s": float(fmt.get("duration", 0.0) or 0.0),
        "size_bytes": int(fmt.get("size", 0) or 0),
    }


def resolve_crop_filter(width: int, height: int, crop_mode: str = "auto") -> Optional[str]:
    """Determine ffmpeg crop filter to extract 1280x720 DE25 HDMI."""
    if crop_mode == "none":
        return None
    if crop_mode != "auto":
        return f"crop={crop_mode}"
    if width == FRAME_W and height == FRAME_H:
        return None
    if width == 2240 and height == FRAME_H:
        # OBS dual-capture layout: left 960px composite, right 1280px DE25 HDMI.
        return "crop=1280:720:960:0"
    raise ValueError(f"Unsupported capture geometry {width}x{height} for auto crop")


def iter_video_frames(
    video_path: Path,
    crop_mode: str = "auto",
    max_frames: Optional[int] = None,
) -> Iterator[np.ndarray]:
    """Stream uint8 (720, 1280, 3) RGB frames from an OBS recording via ffmpeg."""
    meta = probe_video_stream(video_path)
    crop_vf = resolve_crop_filter(meta["width"], meta["height"], crop_mode=crop_mode)
    cmd = ["ffmpeg", "-v", "error", "-i", str(video_path)]
    if crop_vf:
        cmd += ["-vf", crop_vf]
    if max_frames is not None:
        cmd += ["-frames:v", str(int(max_frames))]
    cmd += ["-f", "rawvideo", "-pix_fmt", "rgb24", "-"]

    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    assert proc.stdout is not None
    try:
        while True:
            buf = proc.stdout.read(FRAME_BYTES)
            if not buf or len(buf) < FRAME_BYTES:
                break
            yield np.frombuffer(buf, dtype=np.uint8).reshape((FRAME_H, FRAME_W, 3)).copy()
    finally:
        proc.stdout.close()
        stderr = proc.stderr.read().decode("utf-8", errors="replace") if proc.stderr else ""
        if proc.stderr:
            proc.stderr.close()
        rc = proc.wait(timeout=15)
        if rc != 0 and max_frames is None:
            raise RuntimeError(f"ffmpeg decode failed (rc={rc}): {stderr.strip()}")


def highpass_rms(patch: np.ndarray) -> float:
    """RMS of 4-neighbor Laplacian high-pass residual on a 2D or 3D patch."""
    p = patch.astype(np.float32, copy=False)
    hp = p[1:-1, 1:-1] - 0.25 * (p[:-2, 1:-1] + p[2:, 1:-1] + p[1:-1, :-2] + p[1:-1, 2:])
    return float(np.sqrt(np.mean(hp * hp)))


def compute_comb_map(y_roi: np.ndarray) -> np.ndarray:
    """Compute per-pixel vertical combing amplitude (LSB) on a 2D luma ROI.

    Uses the sign-flipping vertical product:
      comb(r, c) = sqrt(max(0, (y[r] - y[r-1]) * (y[r] - y[r+1])))
    On monotonic edges (clean progressive/BWDIF edges), adjacent vertical
    differences have opposite signs -> product <= 0 -> 0.0 LSB.
    On interlaced weave teeth (both native period-2 and 1.5x scaled period-3
    480i->720p), local peaks and troughs flip sign strongly -> large comb LSB.
    """
    y = y_roi.astype(np.float32, copy=False)
    return np.sqrt(np.maximum(0.0, (y[1:-1] - y[:-2]) * (y[1:-1] - y[2:])))


def is_black_roi(y_roi: np.ndarray) -> bool:
    """Return True if an active luma ROI is effectively black / blanked."""
    return bool(float(y_roi.mean()) < 12.0 and float(np.percentile(y_roi, 95)) < 20.0)


def analyze_motion_frames(
    frames: Iterable[np.ndarray],
    mode: str,
    roi: Tuple[int, int, int, int] = ROI_43_ACTIVE,
    dup_thresh_lsb: float = 0.75,
    motion_pixel_thresh_lsb: float = 8.0,
    comb_pixel_thresh_lsb: float = 12.0,
) -> Tuple[Dict[str, Any], Dict[str, np.ndarray]]:
    """Analyze a full 59.94 fps frame sequence for IVTC cadence, BWDIF motion,
    combing artifacts, and black-frame flickers.

    mode: "ivtc_film" or "bwdif_60i"
    Returns (metrics_dict, representative_frames_dict).
    """
    if mode not in ("ivtc_film", "bwdif_60i"):
        raise ValueError(f"Unknown motion mode: {mode}")

    y0, y1, x0, x1 = roi
    total_frames = 0
    is_black_flags: List[bool] = []
    mads: List[float] = []
    comb_means: List[float] = []
    comb_pcts: List[float] = []
    mean_ys: List[float] = []

    prev_y: Optional[np.ndarray] = None
    first_nonblack_idx: Optional[int] = None
    last_nonblack_idx: Optional[int] = None

    mid_frame: Optional[np.ndarray] = None
    worst_comb_frame: Optional[np.ndarray] = None
    worst_comb_val = -1.0
    sample_frames: List[Tuple[int, np.ndarray]] = []

    for idx, rgb in enumerate(frames):
        total_frames += 1
        y_roi = rgb_to_y(rgb[y0:y1, x0:x1])
        black = is_black_roi(y_roi)
        is_black_flags.append(black)
        mean_ys.append(float(y_roi.mean()))

        if not black:
            if first_nonblack_idx is None:
                first_nonblack_idx = idx
            last_nonblack_idx = idx
            if len(sample_frames) < 40 or idx % 30 == 0:
                sample_frames.append((idx, rgb))

        if prev_y is None:
            mads.append(0.0)
            comb_means.append(0.0)
            comb_pcts.append(0.0)
        else:
            diff = np.abs(y_roi - prev_y)
            mad = float(diff.mean())
            mads.append(mad)

            if not black and not is_black_flags[idx - 1]:
                comb = compute_comb_map(y_roi)
                m_raw = diff > motion_pixel_thresh_lsb
                # Dilate vertical motion mask by +-1 row so comb troughs sitting
                # between two moving field lines are included.
                moving = m_raw[1:-1] | m_raw[:-2] | m_raw[2:]
                n_moving = int(np.count_nonzero(moving))
                if n_moving >= 64:
                    c_mean = float(comb[moving].mean())
                    c_pct = float(100.0 * np.count_nonzero((comb > comb_pixel_thresh_lsb) & moving) / n_moving)
                else:
                    c_mean = 0.0
                    c_pct = 0.0
                comb_means.append(c_mean)
                comb_pcts.append(c_pct)
                if c_pct > worst_comb_val:
                    worst_comb_val = c_pct
                    worst_comb_frame = rgb
            else:
                comb_means.append(0.0)
                comb_pcts.append(0.0)

        prev_y = y_roi

    if first_nonblack_idx is None or last_nonblack_idx is None:
        return (
            {
                "mode": mode,
                "total_frames": total_frames,
                "active_frames": 0,
                "mid_black_frames": 0,
                "error": "No non-black frames detected",
            },
            {},
        )

    # Trim leading/trailing black plus 3 transition frames on each end for stable steady-state.
    start_i = first_nonblack_idx
    end_i = last_nonblack_idx + 1
    active_black = is_black_flags[start_i:end_i]
    mid_black_frames = int(sum(1 for b in active_black if b))
    black_ranges: List[List[int]] = []
    in_blk = False
    blk_s = 0
    for rel_i, b in enumerate(active_black):
        if b and not in_blk:
            in_blk = True
            blk_s = rel_i
        elif not b and in_blk:
            in_blk = False
            black_ranges.append([blk_s, rel_i - 1])
    if in_blk:
        black_ranges.append([blk_s, len(active_black) - 1])

    # Pick a representative frame near the middle of the active window.
    target_mid = (start_i + end_i) // 2
    if sample_frames:
        mid_frame = min(sample_frames, key=lambda item: abs(item[0] - target_mid))[1]

    # Exclude 15 frames at start (initial PLL/IVTC settle) and 5 frames at end (EOF fade/blank).
    steady_start = min(end_i, start_i + 15)
    steady_end = max(steady_start, end_i - 5)
    steady_mads = [
        mads[i]
        for i in range(steady_start, steady_end)
        if not is_black_flags[i] and not is_black_flags[max(0, i - 1)]
    ]
    steady_comb_means = [
        comb_means[i] for i in range(steady_start, steady_end) if not is_black_flags[i]
    ]
    steady_comb_pcts = [
        comb_pcts[i] for i in range(steady_start, steady_end) if not is_black_flags[i]
    ]
    steady_ys = [mean_ys[i] for i in range(steady_start, steady_end) if not is_black_flags[i]]

    # Build hold-length runs from steady transitions.
    runs: List[int] = []
    if steady_mads:
        cur_run = 1
        for mad in steady_mads[1:]:
            if mad >= dup_thresh_lsb:
                runs.append(cur_run)
                cur_run = 1
            else:
                cur_run += 1
        runs.append(cur_run)

    # Trim first & last partial runs; keep runs in [1..6] for cadence statistics
    # (runs > 6 indicate static camera pauses / still titles).
    inner_runs = runs[1:-1] if len(runs) > 2 else runs
    motion_runs = [r for r in inner_runs if 1 <= r <= 6]

    n_trans = max(1, len(steady_mads) - 1)
    n_unique_trans = sum(1 for m in steady_mads[1:] if m >= dup_thresh_lsb)
    unique_frame_ratio = float(n_unique_trans / n_trans)

    if motion_runs:
        cadence_23_ratio = float(sum(1 for r in motion_runs if r in (2, 3)) / len(motion_runs))
        run_len_1_ratio = float(sum(1 for r in motion_runs if r == 1) / len(motion_runs))
        mean_hold_len = float(sum(motion_runs) / len(motion_runs))
        pairs_23 = [
            (motion_runs[i], motion_runs[i + 1])
            for i in range(len(motion_runs) - 1)
            if motion_runs[i] in (2, 3) and motion_runs[i + 1] in (2, 3)
        ]
        if pairs_23:
            cadence_alt_ratio = float(
                sum(1 for a, b in pairs_23 if a != b) / len(pairs_23)
            )
        else:
            cadence_alt_ratio = 0.0
    else:
        cadence_23_ratio = 0.0
        run_len_1_ratio = 0.0
        mean_hold_len = 0.0
        cadence_alt_ratio = 0.0

    # Histogram of run lengths 1..6 plus 7+
    run_hist: Dict[str, int] = {str(k): 0 for k in range(1, 7)}
    run_hist["7+"] = 0
    for r in inner_runs:
        if r >= 7:
            run_hist["7+"] += 1
        else:
            run_hist[str(r)] += 1

    mads_arr = np.asarray(steady_mads[1:] if len(steady_mads) > 1 else [0.0], dtype=np.float32)
    comb_mean_arr = np.asarray(steady_comb_means or [0.0], dtype=np.float32)
    comb_pct_arr = np.asarray(steady_comb_pcts or [0.0], dtype=np.float32)

    metrics: Dict[str, Any] = {
        "mode": mode,
        "total_frames": int(total_frames),
        "active_frames": int(end_i - start_i),
        "steady_frames": int(len(steady_mads)),
        "mid_black_frames": mid_black_frames,
        "mid_black_ranges": black_ranges,
        "dup_thresh_lsb": float(dup_thresh_lsb),
        "unique_frame_ratio": round(unique_frame_ratio, 4),
        "cadence_23_ratio": round(cadence_23_ratio, 4),
        "cadence_alt_ratio": round(cadence_alt_ratio, 4),
        "run_len_1_ratio": round(run_len_1_ratio, 4),
        "mean_hold_len": round(mean_hold_len, 3),
        "motion_runs_count": int(len(motion_runs)),
        "run_hist": run_hist,
        "mad_p10": round(float(np.percentile(mads_arr, 10)), 3),
        "mad_p50": round(float(np.percentile(mads_arr, 50)), 3),
        "mad_p90": round(float(np.percentile(mads_arr, 90)), 3),
        "comb_mean_p95": round(float(np.percentile(comb_mean_arr, 95)), 3),
        "comb_mean_max": round(float(comb_mean_arr.max()), 3),
        "comb_pixel_pct_p95": round(float(np.percentile(comb_pct_arr, 95)), 3),
        "comb_pixel_pct_max": round(float(comb_pct_arr.max()), 3),
        "mean_y": round(float(np.mean(steady_ys)) if steady_ys else 0.0, 2),
    }

    rep: Dict[str, np.ndarray] = {}
    if mid_frame is not None:
        rep["mid"] = mid_frame
    if worst_comb_frame is not None:
        rep["worst_comb"] = worst_comb_frame
    return metrics, rep


def analyze_motion_video(
    video_path: Path,
    mode: str,
    roi: Tuple[int, int, int, int] = ROI_43_ACTIVE,
    crop_mode: str = "auto",
    dup_thresh_lsb: float = 0.75,
) -> Tuple[Dict[str, Any], Dict[str, np.ndarray]]:
    """Decode an OBS MKV/MP4 recording and run analyze_motion_frames."""
    meta = probe_video_stream(video_path)
    metrics, rep = analyze_motion_frames(
        iter_video_frames(video_path, crop_mode=crop_mode),
        mode=mode,
        roi=roi,
        dup_thresh_lsb=dup_thresh_lsb,
    )
    metrics["video_meta"] = meta
    return metrics, rep


def analyze_lightyears_patterns(
    named_frames: Sequence[Tuple[str, np.ndarray]],
) -> Tuple[Dict[str, Any], Dict[str, Tuple[str, np.ndarray]]]:
    """Identify and measure the 5 LightYearsAhead Pioneer HE010 test patterns.

    Patterns detected automatically regardless of small start-time offsets:
      1. smpte_bars: SMPTE 75% color bars
      2. greyscale_10step: 10-step luminance staircase
      3. multiburst: 0.5-4.2 MHz frequency multiburst
      4. crosshatch: white crosshatch grid + dots on black
      5. white_window: centered white window on black (overshoot / ringing)
    """
    nonblack: List[Tuple[str, np.ndarray]] = []
    for name, arr in named_frames:
        a = arr.astype(np.float32, copy=False)
        if float(a[100:620, 220:1060].mean()) > 10.0:
            nonblack.append((name, a))

    matched: Dict[str, Tuple[str, np.ndarray]] = {}
    out: Dict[str, Any] = {
        "total_frames": len(named_frames),
        "nonblack_frames": len(nonblack),
    }

    # 1) SMPTE Color Bars
    smpte_candidates: List[Tuple[float, str, np.ndarray]] = []
    for name, a in nonblack:
        top = a[100:400, 220:1060]
        chroma = float(
            np.abs(top[:, :, 0] - top[:, :, 1]).mean()
            + np.abs(top[:, :, 2] - top[:, :, 1]).mean()
        )
        vstd = float(top.std(axis=0).mean())
        if chroma > 60.0 and vstd < 8.0:
            smpte_candidates.append((vstd, name, a))
    if smpte_candidates:
        smpte_candidates.sort(key=lambda t: t[0])
        _, name, a = smpte_candidates[0]
        matched["smpte_bars"] = (name, a)
        bar_xs = [240, 360, 490, 620, 750, 880, 1000]
        noise_list = []
        means = []
        for bx in bar_xs:
            patch = a[120:420, bx - 25 : bx + 25]
            means.append([round(float(v), 2) for v in patch.mean(axis=(0, 1))])
            noise_list.append(highpass_rms(patch))
        out["smpte_bars"] = {
            "frame": name,
            "avg_hp_noise": round(float(np.mean(noise_list)), 3),
            "max_hp_noise": round(float(np.max(noise_list)), 3),
            "white_rgb": means[0],
            "red_rgb": means[5],
            "blue_rgb": means[6],
        }

    # 2) 10-Step Greyscale Staircase
    for name, a in nonblack:
        mid = a[150:550, 220:1060]
        chroma = float(
            np.abs(mid[:, :, 0] - mid[:, :, 1]).mean()
            + np.abs(mid[:, :, 2] - mid[:, :, 1]).mean()
        )
        prof = mid.mean(axis=(0, 2))
        if (
            chroma < 3.5
            and float(prof[-40:].mean()) > 220.0
            and float(prof[:40].mean()) < 15.0
            and float(mid.std(axis=0).mean()) < 6.0
        ):
            matched["greyscale_10step"] = (name, a)
            chroma_err = float(
                np.mean(
                    np.abs(mid[:, :, 0] - mid[:, :, 1])
                    + np.abs(mid[:, :, 2] - mid[:, :, 1])
                )
                / 2.0
            )
            step_ys = []
            for k in range(10):
                x0 = 240 + int(k * 82)
                step_ys.append(round(float(a[200:520, x0 : x0 + 40].mean()), 2))
            diffs = [step_ys[i + 1] - step_ys[i] for i in range(9)]
            out["greyscale_10step"] = {
                "frame": name,
                "chroma_leak": round(chroma_err, 3),
                "step_ys": step_ys,
                "step0_black": step_ys[0],
                "step9_white": step_ys[-1],
                "monotonic": bool(all(d > 2.0 for d in diffs)),
                "min_step_delta": round(float(min(diffs)), 2),
            }
            break

    # 3) Multiburst (0.5 - 4.2 MHz)
    for name, a in nonblack:
        mid = a[150:550, 200:1060]
        chroma = float(
            np.abs(mid[:, :, 0] - mid[:, :, 1]).mean()
            + np.abs(mid[:, :, 2] - mid[:, :, 1]).mean()
        )
        hx = float(np.abs(np.diff(mid.mean(axis=2), axis=1)).mean())
        if chroma < 6.0 and hx > 18.0 and float(a[200:500, 200:250].mean()) > 220.0:
            matched["multiburst"] = (name, a)
            right_bursts = a[100:600, 680:1050]
            rainbow_rms = float(
                np.sqrt(
                    np.mean(
                        (right_bursts[:, :, 0] - right_bursts[:, :, 1]) ** 2
                        + (right_bursts[:, :, 2] - right_bursts[:, :, 1]) ** 2
                    )
                    / 2.0
                )
            )
            y = rgb_to_y(a)
            burst_ranges = [
                (305, 405),
                (440, 540),
                (575, 675),
                (710, 810),
                (845, 945),
                (975, 1055),
            ]
            mods = []
            for x0, x1 in burst_ranges:
                prof = y[200:500, x0:x1].mean(axis=0)
                mods.append(round(float(prof.max() - prof.min()), 2))
            out["multiburst"] = {
                "frame": name,
                "rainbow_rms": round(rainbow_rms, 3),
                "burst_pp": mods,
            }
            break

    # 4) Crosshatch + Dots (sparse bright thin lines/dots on black background)
    for name, a in nonblack:
        if any(m[0] == name for m in matched.values()):
            continue
        roi = a[100:620, 220:1060]
        y_roi = rgb_to_y(roi)
        chroma = float(
            np.abs(roi[:, :, 0] - roi[:, :, 1]).mean()
            + np.abs(roi[:, :, 2] - roi[:, :, 1]).mean()
        )
        mean_y = float(y_roi.mean())
        med_y = float(np.median(y_roi))
        p995_y = float(np.percentile(y_roi, 99.5))
        bright_frac = float(np.mean(y_roi > 150.0))
        # Crosshatch has dark background (median < 12), sparse bright grid lines (1%-12%), low chroma.
        if (
            chroma < 5.0
            and med_y < 12.0
            and 11.0 <= mean_y <= 55.0
            and p995_y > 190.0
            and 0.01 <= bright_frac <= 0.15
        ):
            matched["crosshatch"] = (name, a)
            chroma_err = float(
                np.mean(
                    np.abs(roi[:, :, 0] - roi[:, :, 1])
                    + np.abs(roi[:, :, 2] - roi[:, :, 1])
                )
                / 2.0
            )
            out["crosshatch"] = {
                "frame": name,
                "bg_median_y": round(med_y, 2),
                "line_peak_p995": round(p995_y, 2),
                "bright_pct": round(100.0 * bright_frac, 2),
                "chroma_leak": round(chroma_err, 3),
            }
            break

    # 5) White Window on Black
    for name, a in nonblack:
        center = float(a[290:430, 520:760].mean())
        bg = float(a[80:160, 250:1030].mean())
        if center > 230.0 and bg < 12.0:
            matched["white_window"] = (name, a)
            y = rgb_to_y(a)
            prof = y[300:420, 350:930].mean(axis=0)
            bg_val = float(prof[:60].mean())
            hi_val = float(prof[220:360].mean())
            overshoot = max(0.0, float(prof.max() - hi_val))
            undershoot = max(0.0, float(bg_val - prof.min()))
            overshoot_pct = 100.0 * overshoot / max(hi_val - bg_val, 1.0)
            out["white_window"] = {
                "frame": name,
                "black_y": round(bg_val, 2),
                "white_y": round(hi_val, 2),
                "overshoot_lsb": round(overshoot, 3),
                "overshoot_pct": round(overshoot_pct, 3),
                "undershoot_lsb": round(undershoot, 3),
            }
            break

    out["patterns_found"] = sorted(matched.keys())
    return out, matched


def pick_best_active_frame(
    named_frames: Sequence[Tuple[str, np.ndarray]],
    roi: Tuple[int, int, int, int] = ROI_T2_SCOPE,
) -> Tuple[str, np.ndarray]:
    """Select the sharpest / highest-contrast non-black frame from a short burst."""
    y0, y1, x0, x1 = roi
    best_item: Optional[Tuple[str, np.ndarray]] = None
    best_score = -1.0
    for name, arr in named_frames:
        a = arr.astype(np.float32, copy=False)
        score = float(a[y0:y1, x0:x1].std())
        if score > best_score:
            best_score = score
            best_item = (name, a)
    if best_item is None:
        raise ValueError("No frames provided")
    return best_item


def measure_sarah_frame(rgb: np.ndarray) -> Dict[str, float]:
    """Measure dark-blue wall noise, black bar level, and arm edge sharpness on T2 Sarah."""
    a = rgb.astype(np.float32, copy=False)
    y = rgb_to_y(a)
    wall_y = y[240:380, 260:420]
    wall_c = a[240:380, 260:420, 2] - a[240:380, 260:420, 1]
    active_y = y[180:540, 200:1080]
    bar_y = y[60:140, 300:980]
    arm_y = y[260:520, 480:860]
    gx = np.abs(np.diff(arm_y, axis=1))
    return {
        "wall_hp": round(highpass_rms(wall_y), 3),
        "wall_chroma_hp": round(highpass_rms(wall_c), 3),
        "bar_y": round(float(bar_y.mean()), 3),
        "mean_y": round(float(active_y.mean()), 3),
        "arm_edge_p95": round(float(np.percentile(gx, 95)), 3),
    }


def analyze_sarah_dnr(
    mode_frames: Dict[str, Tuple[str, np.ndarray]],
) -> Dict[str, Any]:
    """Analyze T2 Sarah across DNR modes off/low/med/high."""
    modes_out: Dict[str, Any] = {}
    for mode in ("off", "low", "med", "high"):
        if mode not in mode_frames:
            continue
        fname, arr = mode_frames[mode]
        m = measure_sarah_frame(arr)
        m["frame"] = fname
        modes_out[mode] = m

    summary: Dict[str, Any] = {"modes": modes_out}
    if all(k in modes_out for k in ("off", "low", "med", "high")):
        off_hp = modes_out["off"]["wall_hp"]
        low_hp = modes_out["low"]["wall_hp"]
        med_hp = modes_out["med"]["wall_hp"]
        high_hp = modes_out["high"]["wall_hp"]
        off_edge = max(modes_out["off"]["arm_edge_p95"], 1e-3)
        med_edge = modes_out["med"]["arm_edge_p95"]
        summary["wall_hp_monotonic"] = bool(
            low_hp < off_hp and med_hp < low_hp and high_hp <= med_hp + 0.08
        )
        summary["med_noise_reduction_pct"] = round(
            100.0 * (1.0 - med_hp / max(off_hp, 1e-3)), 2
        )
        summary["high_noise_reduction_pct"] = round(
            100.0 * (1.0 - high_hp / max(off_hp, 1e-3)), 2
        )
        summary["med_edge_retention_ratio"] = round(med_edge / off_edge, 4)
    return summary


def stack_vertical_png(
    panels: Sequence[Tuple[str, np.ndarray]],
    out_path: Path,
    crop_box: Optional[Tuple[int, int, int, int]] = None,
) -> Path:
    """Stack labeled panels vertically (on top of each other) and save PNG."""
    pil_panels: List[Tuple[str, Image.Image]] = []
    for label, arr in panels:
        im = Image.fromarray(np.clip(arr, 0, 255).astype(np.uint8), mode="RGB")
        if crop_box is not None:
            im = im.crop(crop_box)
        pil_panels.append((label, im))

    width = max(im.width for _, im in pil_panels)
    bar_h = 26
    total_h = sum(im.height + bar_h for _, im in pil_panels)
    canvas = Image.new("RGB", (width, total_h), (18, 18, 22))
    draw = ImageDraw.Draw(canvas)
    y = 0
    for label, im in pil_panels:
        draw.rectangle([0, y, width, y + bar_h], fill=(28, 30, 38))
        draw.text((10, y + 7), label, fill=(235, 240, 248))
        canvas.paste(im, (0, y + bar_h))
        y += bar_h + im.height
    out_path.parent.mkdir(parents=True, exist_ok=True)
    canvas.save(out_path)
    return out_path


def _check(
    checks: List[Dict[str, Any]],
    name: str,
    passed: bool,
    actual: Any,
    rule: str,
    tier: str = "invariant",
) -> None:
    checks.append(
        {
            "name": name,
            "tier": tier,
            "passed": bool(passed),
            "actual": actual,
            "rule": rule,
        }
    )


def evaluate_report(
    measured: Dict[str, Any],
    baseline: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    """Run two-tier (hard invariants + baseline regression) evaluation."""
    checks: List[Dict[str, Any]] = []
    clips = measured.get("clips", {})
    base_clips = (baseline or {}).get("clips", {})

    # System / transport invariants for every executed clip
    for clip_name, cdata in clips.items():
        tr = cdata.get("transport", {})
        if tr:
            _check(
                checks,
                f"{clip_name}.rx_ok",
                tr.get("rx_ok", False),
                tr.get("rx_ok"),
                "rx_ok == True",
            )
            if "discarded_blocks" in tr and tr["discarded_blocks"] is not None:
                _check(
                    checks,
                    f"{clip_name}.discarded_blocks",
                    tr["discarded_blocks"] == 0,
                    tr["discarded_blocks"],
                    "== 0",
                )
            if "dnr_applied_ok" in tr:
                _check(
                    checks,
                    f"{clip_name}.dnr_applied_ok",
                    tr["dnr_applied_ok"],
                    tr["dnr_applied_ok"],
                    "== True",
                )

    if "dmesg_errors" in measured:
        _check(
            checks,
            "system.dmesg_errors",
            measured["dmesg_errors"] == 0,
            measured["dmesg_errors"],
            "== 0",
        )

    # 1) lightyears_patterns
    if "lightyears_patterns" in clips:
        ly = clips["lightyears_patterns"].get("metrics", {})
        bly = base_clips.get("lightyears_patterns", {}).get("metrics", {})
        expected_pats = [
            "crosshatch",
            "greyscale_10step",
            "multiburst",
            "smpte_bars",
            "white_window",
        ]
        found = ly.get("patterns_found", [])
        _check(
            checks,
            "lightyears_patterns.all_5_detected",
            all(p in found for p in expected_pats),
            found,
            f"contains {expected_pats}",
        )
        if "smpte_bars" in ly:
            sb = ly["smpte_bars"]
            _check(
                checks,
                "lightyears_patterns.smpte.max_hp_noise",
                sb["max_hp_noise"] <= 4.0,
                sb["max_hp_noise"],
                "<= 4.0 LSB",
            )
            if "smpte_bars" in bly:
                bsb = bly["smpte_bars"]
                _check(
                    checks,
                    "lightyears_patterns.smpte.max_hp_noise.baseline",
                    sb["max_hp_noise"] <= bsb["max_hp_noise"] + 0.6,
                    sb["max_hp_noise"],
                    f"<= {bsb['max_hp_noise'] + 0.6:.3f} (base {bsb['max_hp_noise']})",
                    tier="baseline",
                )
                w_err = max(abs(a - b) for a, b in zip(sb["white_rgb"], bsb["white_rgb"]))
                _check(
                    checks,
                    "lightyears_patterns.smpte.white_rgb.baseline",
                    w_err <= 5.0,
                    sb["white_rgb"],
                    f"within +-5.0 of {bsb['white_rgb']}",
                    tier="baseline",
                )
                r_err = max(abs(a - b) for a, b in zip(sb["red_rgb"], bsb["red_rgb"]))
                _check(
                    checks,
                    "lightyears_patterns.smpte.red_rgb.baseline",
                    r_err <= 6.0,
                    sb["red_rgb"],
                    f"within +-6.0 of {bsb['red_rgb']}",
                    tier="baseline",
                )
        if "greyscale_10step" in ly:
            gs = ly["greyscale_10step"]
            _check(
                checks,
                "lightyears_patterns.greyscale.monotonic",
                gs["monotonic"],
                gs["monotonic"],
                "== True",
            )
            _check(
                checks,
                "lightyears_patterns.greyscale.chroma_leak",
                gs["chroma_leak"] <= 3.0,
                gs["chroma_leak"],
                "<= 3.0 LSB",
            )
            if "greyscale_10step" in bly:
                bgs = bly["greyscale_10step"]
                _check(
                    checks,
                    "lightyears_patterns.greyscale.chroma_leak.baseline",
                    gs["chroma_leak"] <= bgs["chroma_leak"] + 0.6,
                    gs["chroma_leak"],
                    f"<= {bgs['chroma_leak'] + 0.6:.3f} (base {bgs['chroma_leak']})",
                    tier="baseline",
                )
                _check(
                    checks,
                    "lightyears_patterns.greyscale.step0_black.baseline",
                    abs(gs["step0_black"] - bgs["step0_black"]) <= 3.0,
                    gs["step0_black"],
                    f"within +-3.0 of {bgs['step0_black']}",
                    tier="baseline",
                )
        if "multiburst" in ly:
            mb = ly["multiburst"]
            _check(
                checks,
                "lightyears_patterns.multiburst.rainbow_rms",
                mb["rainbow_rms"] <= 6.0,
                mb["rainbow_rms"],
                "<= 6.0 LSB",
            )
            _check(
                checks,
                "lightyears_patterns.multiburst.hf_4p2mhz_pp",
                mb["burst_pp"][-1] >= 150.0,
                mb["burst_pp"][-1],
                ">= 150.0 LSB",
            )
            if "multiburst" in bly:
                bmb = bly["multiburst"]
                _check(
                    checks,
                    "lightyears_patterns.multiburst.rainbow_rms.baseline",
                    mb["rainbow_rms"] <= bmb["rainbow_rms"] + 1.0,
                    mb["rainbow_rms"],
                    f"<= {bmb['rainbow_rms'] + 1.0:.3f} (base {bmb['rainbow_rms']})",
                    tier="baseline",
                )
                min_drop = min(a - b for a, b in zip(mb["burst_pp"], bmb["burst_pp"]))
                _check(
                    checks,
                    "lightyears_patterns.multiburst.burst_pp.baseline",
                    min_drop >= -15.0,
                    mb["burst_pp"],
                    f"all bursts >= baseline - 15.0 ({bmb['burst_pp']})",
                    tier="baseline",
                )
        if "white_window" in ly:
            ww = ly["white_window"]
            _check(
                checks,
                "lightyears_patterns.white_window.overshoot_pct",
                ww["overshoot_pct"] <= 2.0,
                ww["overshoot_pct"],
                "<= 2.0% (zero ringing)",
            )
            if "white_window" in bly:
                bww = bly["white_window"]
                _check(
                    checks,
                    "lightyears_patterns.white_window.overshoot_pct.baseline",
                    ww["overshoot_pct"] <= bww["overshoot_pct"] + 0.75,
                    ww["overshoot_pct"],
                    f"<= {bww['overshoot_pct'] + 0.75:.3f}% (base {bww['overshoot_pct']}%)",
                    tier="baseline",
                )
                _check(
                    checks,
                    "lightyears_patterns.white_window.undershoot_lsb.baseline",
                    ww["undershoot_lsb"] <= bww["undershoot_lsb"] + 2.0,
                    ww["undershoot_lsb"],
                    f"<= {bww['undershoot_lsb'] + 2.0:.2f} (base {bww['undershoot_lsb']})",
                    tier="baseline",
                )

    # 2) Film IVTC clips (ninja_ivtc, t2_motion)
    for clip_name, min_cad23 in (("ninja_ivtc", 0.75), ("t2_motion", 0.70)):
        if clip_name not in clips:
            continue
        m = clips[clip_name].get("metrics", {})
        bm = base_clips.get(clip_name, {}).get("metrics", {})
        _check(
            checks,
            f"{clip_name}.active_frames",
            m.get("active_frames", 0) >= 400,
            m.get("active_frames", 0),
            ">= 400",
        )
        _check(
            checks,
            f"{clip_name}.mid_black_frames",
            m.get("mid_black_frames", 999) == 0,
            m.get("mid_black_frames"),
            "== 0",
        )
        _check(
            checks,
            f"{clip_name}.cadence_23_ratio",
            m.get("cadence_23_ratio", 0.0) >= min_cad23,
            m.get("cadence_23_ratio"),
            f">= {min_cad23}",
        )
        _check(
            checks,
            f"{clip_name}.comb_pixel_pct_p95",
            m.get("comb_pixel_pct_p95", 999.0) <= 15.0,
            m.get("comb_pixel_pct_p95"),
            "<= 15.0% of moving pixels",
        )
        if bm:
            lim_cad = max(0.0, bm["cadence_23_ratio"] - 0.12)
            _check(
                checks,
                f"{clip_name}.cadence_23_ratio.baseline",
                m["cadence_23_ratio"] >= lim_cad,
                m["cadence_23_ratio"],
                f">= {lim_cad:.3f} (base {bm['cadence_23_ratio']})",
                tier="baseline",
            )
            lim_comb = max(bm["comb_pixel_pct_p95"] * 1.6, bm["comb_pixel_pct_p95"] + 3.0)
            _check(
                checks,
                f"{clip_name}.comb_pixel_pct_p95.baseline",
                m["comb_pixel_pct_p95"] <= lim_comb,
                m["comb_pixel_pct_p95"],
                f"<= {lim_comb:.3f}% (base {bm['comb_pixel_pct_p95']}%)",
                tier="baseline",
            )

    # 3) 60i BWDIF clip (lightyears_60i)
    if "lightyears_60i" in clips:
        m = clips["lightyears_60i"].get("metrics", {})
        bm = base_clips.get("lightyears_60i", {}).get("metrics", {})
        _check(
            checks,
            "lightyears_60i.active_frames",
            m.get("active_frames", 0) >= 400,
            m.get("active_frames", 0),
            ">= 400",
        )
        _check(
            checks,
            "lightyears_60i.mid_black_frames",
            m.get("mid_black_frames", 999) == 0,
            m.get("mid_black_frames"),
            "== 0",
        )
        _check(
            checks,
            "lightyears_60i.unique_frame_ratio",
            m.get("unique_frame_ratio", 0.0) >= 0.75,
            m.get("unique_frame_ratio"),
            ">= 0.75 (59.94Hz BWDIF motion)",
        )
        _check(
            checks,
            "lightyears_60i.comb_pixel_pct_p95",
            m.get("comb_pixel_pct_p95", 999.0) <= 20.0,
            m.get("comb_pixel_pct_p95"),
            "<= 20.0% of moving pixels",
        )
        if bm:
            lim_u = max(0.0, bm["unique_frame_ratio"] - 0.12)
            _check(
                checks,
                "lightyears_60i.unique_frame_ratio.baseline",
                m["unique_frame_ratio"] >= lim_u,
                m["unique_frame_ratio"],
                f">= {lim_u:.3f} (base {bm['unique_frame_ratio']})",
                tier="baseline",
            )
            lim_comb = max(bm["comb_pixel_pct_p95"] * 1.6, bm["comb_pixel_pct_p95"] + 3.5)
            _check(
                checks,
                "lightyears_60i.comb_pixel_pct_p95.baseline",
                m["comb_pixel_pct_p95"] <= lim_comb,
                m["comb_pixel_pct_p95"],
                f"<= {lim_comb:.3f}% (base {bm['comb_pixel_pct_p95']}%)",
                tier="baseline",
            )

    # 4) t2_sarah_dnr
    if "t2_sarah_dnr" in clips:
        s = clips["t2_sarah_dnr"].get("metrics", {})
        bs = base_clips.get("t2_sarah_dnr", {}).get("metrics", {})
        _check(
            checks,
            "t2_sarah_dnr.wall_hp_monotonic",
            s.get("wall_hp_monotonic", False),
            s.get("wall_hp_monotonic"),
            "== True (high <= med < low < off)",
        )
        _check(
            checks,
            "t2_sarah_dnr.med_noise_reduction_pct",
            s.get("med_noise_reduction_pct", 0.0) >= 15.0,
            s.get("med_noise_reduction_pct"),
            ">= 15.0%",
        )
        _check(
            checks,
            "t2_sarah_dnr.med_edge_retention_ratio",
            0.80 <= s.get("med_edge_retention_ratio", 0.0) <= 1.12,
            s.get("med_edge_retention_ratio"),
            "in [0.80, 1.12]",
        )
        if "off" in s.get("modes", {}):
            bar_y = s["modes"]["off"]["bar_y"]
            _check(
                checks,
                "t2_sarah_dnr.off.bar_y",
                4.0 <= bar_y <= 12.0,
                bar_y,
                "in [4.0, 12.0] LSB",
            )
        if bs and "modes" in bs and "modes" in s:
            for mode in ("off", "med"):
                if mode in s["modes"] and mode in bs["modes"]:
                    cur = s["modes"][mode]
                    ref = bs["modes"][mode]
                    _check(
                        checks,
                        f"t2_sarah_dnr.{mode}.wall_hp.baseline",
                        cur["wall_hp"] <= ref["wall_hp"] + 0.5,
                        cur["wall_hp"],
                        f"<= {ref['wall_hp'] + 0.5:.3f} (base {ref['wall_hp']})",
                        tier="baseline",
                    )
                    _check(
                        checks,
                        f"t2_sarah_dnr.{mode}.arm_edge_p95.baseline",
                        cur["arm_edge_p95"] >= ref["arm_edge_p95"] - 1.5,
                        cur["arm_edge_p95"],
                        f">= {ref['arm_edge_p95'] - 1.5:.3f} (base {ref['arm_edge_p95']})",
                        tier="baseline",
                    )

    # 5) notld_dropouts (heavy dropout / click-ringing stress test)
    if "notld_dropouts" in clips:
        m = clips["notld_dropouts"].get("metrics", {})
        bm = base_clips.get("notld_dropouts", {}).get("metrics", {})
        _check(
            checks,
            "notld_dropouts.active_frames",
            m.get("active_frames", 0) >= 400,
            m.get("active_frames", 0),
            ">= 400",
        )
        _check(
            checks,
            "notld_dropouts.mid_black_frames",
            m.get("mid_black_frames", 999) == 0,
            m.get("mid_black_frames"),
            "== 0",
        )
        _check(
            checks,
            "notld_dropouts.comb_pixel_pct_p95",
            m.get("comb_pixel_pct_p95", 999.0) <= 15.0,
            m.get("comb_pixel_pct_p95"),
            "<= 15.0% of moving pixels",
        )
        if bm:
            lim_comb = max(bm["comb_pixel_pct_p95"] * 1.6, bm["comb_pixel_pct_p95"] + 3.0)
            _check(
                checks,
                "notld_dropouts.comb_pixel_pct_p95.baseline",
                m["comb_pixel_pct_p95"] <= lim_comb,
                m["comb_pixel_pct_p95"],
                f"<= {lim_comb:.3f}% (base {bm['comb_pixel_pct_p95']}%)",
                tier="baseline",
            )

    failed = [c for c in checks if not c["passed"]]
    return {
        "passed": len(failed) == 0,
        "total_checks": len(checks),
        "failed_count": len(failed),
        "checks": checks,
    }
