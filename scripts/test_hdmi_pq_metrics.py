"""Unit tests for scripts/hdmi_pq_metrics.py."""

from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

import numpy as np
from PIL import Image

from scripts.hdmi_pq_metrics import (
    FRAME_H,
    FRAME_W,
    analyze_lightyears_patterns,
    analyze_motion_frames,
    analyze_sarah_dnr,
    compute_comb_map,
    evaluate_report,
    resolve_crop_filter,
    stack_vertical_png,
)


def _moving_bar_frame(x_pos: int, combed: bool = False) -> np.ndarray:
    """Create a synthetic 1280x720 frame with a moving vertical white bar."""
    img = np.full((FRAME_H, FRAME_W, 3), 24, dtype=np.uint8)
    x0 = max(220, min(1000, x_pos))
    x1 = min(1060, x0 + 90)
    if not combed:
        img[120:600, x0:x1] = 220
    else:
        # Simulate severe interlaced weave combing shifted by 24px on alternating lines
        # (including period-3 pattern after 480i->720p 1.5x vertical scaling).
        x0_b = min(1000, x0 + 24)
        x1_b = min(1060, x0_b + 90)
        for r in range(120, 600):
            if r % 3 == 0:
                img[r, x0:x1] = 220
            else:
                img[r, x0_b:x1_b] = 220
    return img


class TestHdmiPqMetrics(unittest.TestCase):
    def test_crop_filter_resolution(self) -> None:
        self.assertIsNone(resolve_crop_filter(1280, 720, "auto"))
        self.assertEqual(resolve_crop_filter(2240, 720, "auto"), "crop=1280:720:960:0")
        self.assertIsNone(resolve_crop_filter(2240, 720, "none"))
        with self.assertRaises(ValueError):
            resolve_crop_filter(1920, 1080, "auto")

    def test_ivtc_23_film_cadence_and_black_flicker(self) -> None:
        # 5 black lead-in + 200 film frames in exact 2:3 pulldown (500 output frames) + 5 black tail
        frames = [np.full((FRAME_H, FRAME_W, 3), 6, dtype=np.uint8) for _ in range(5)]
        rng = np.random.default_rng(1)
        x = 260
        for k in range(180):
            hold = 2 if (k % 2 == 0) else 3
            base = _moving_bar_frame(260 + ((k * 13) % 620), combed=False)
            for _ in range(hold):
                # Add tiny +/-0.2 LSB capture jitter
                jitter = rng.integers(0, 2, size=(FRAME_H, FRAME_W, 1), dtype=np.uint8)
                frames.append(np.clip(base.astype(np.int16) + jitter, 0, 255).astype(np.uint8))
        frames.extend(np.full((FRAME_H, FRAME_W, 3), 6, dtype=np.uint8) for _ in range(5))

        m, rep = analyze_motion_frames(frames, mode="ivtc_film")
        self.assertEqual(m["mid_black_frames"], 0)
        self.assertGreaterEqual(m["cadence_23_ratio"], 0.98)
        self.assertGreaterEqual(m["cadence_alt_ratio"], 0.98)
        self.assertAlmostEqual(m["mean_hold_len"], 2.5, delta=0.1)
        self.assertLess(m["comb_pixel_pct_p95"], 0.5)
        self.assertIn("mid", rep)

        # Inject a single mid-clip black flicker and verify detection.
        frames[150] = np.full((FRAME_H, FRAME_W, 3), 5, dtype=np.uint8)
        m2, _ = analyze_motion_frames(frames, mode="ivtc_film")
        self.assertEqual(m2["mid_black_frames"], 1)

    def test_60i_bwdif_unique_frames_and_combing_detector(self) -> None:
        clean_frames = [
            _moving_bar_frame(260 + ((k * 7) % 620), combed=False) for k in range(120)
        ]
        m_clean, _ = analyze_motion_frames(clean_frames, mode="bwdif_60i")
        self.assertEqual(m_clean["mid_black_frames"], 0)
        self.assertGreaterEqual(m_clean["unique_frame_ratio"], 0.98)
        self.assertGreaterEqual(m_clean["run_len_1_ratio"], 0.98)
        self.assertLess(m_clean["comb_pixel_pct_p95"], 0.5)

        combed_frames = [
            _moving_bar_frame(260 + ((k * 7) % 620), combed=True) for k in range(120)
        ]
        m_comb, _ = analyze_motion_frames(combed_frames, mode="bwdif_60i")
        self.assertGreater(m_comb["comb_pixel_pct_p95"], 12.0)
        self.assertGreater(m_comb["comb_mean_p95"], 25.0)

        # Verify monotonic horizontal edge gives 0 combing.
        step = np.zeros((64, 64), dtype=np.float32)
        step[32:, :] = 200.0
        self.assertEqual(float(compute_comb_map(step).max()), 0.0)

    def test_lightyears_5_patterns_and_baseline_eval(self) -> None:
        # 1) SMPTE bars
        smpte = np.full((FRAME_H, FRAME_W, 3), 8, dtype=np.float32)
        colors = [
            (200, 200, 200),
            (200, 200, 16),
            (16, 200, 200),
            (16, 200, 16),
            (200, 16, 200),
            (200, 16, 16),
            (16, 16, 200),
        ]
        xs = [180, 300, 425, 555, 685, 815, 945, 1080]
        for i, c in enumerate(colors):
            smpte[60:520, xs[i] : xs[i + 1]] = c

        # 2) 10-step greyscale
        grey = np.full((FRAME_H, FRAME_W, 3), 8, dtype=np.float32)
        for k in range(10):
            x0 = 220 + k * 84
            val = 8.0 + k * 27.0
            grey[60:660, x0 : x0 + 84] = val

        # 3) Multiburst
        mb = np.full((FRAME_H, FRAME_W, 3), 120, dtype=np.float32)
        mb[60:660, 180:260] = 240.0
        burst_ranges = [(305, 405), (440, 540), (575, 675), (710, 810), (845, 945), (975, 1055)]
        for idx, (x0, x1) in enumerate(burst_ranges):
            cols = np.arange(x1 - x0, dtype=np.float32)
            freq = 0.08 * (idx + 1)
            wave = 128.0 + 110.0 * np.sin(2.0 * np.pi * freq * cols)
            mb[60:660, x0:x1, :] = wave[None, :, None]

        # 4) Crosshatch
        ch = np.full((FRAME_H, FRAME_W, 3), 7, dtype=np.float32)
        for r in range(120, 620, 60):
            ch[r : r + 2, 220:1060] = 235.0
        for c in range(240, 1060, 80):
            ch[100:620, c : c + 2] = 235.0

        # 5) White window
        ww = np.full((FRAME_H, FRAME_W, 3), 7, dtype=np.float32)
        ww[220:500, 480:800] = 250.0

        black = np.full((FRAME_H, FRAME_W, 3), 6, dtype=np.float32)
        metrics, matched = analyze_lightyears_patterns(
            [
                ("0000.png", black),
                ("0001.png", smpte),
                ("0002.png", grey),
                ("0003.png", mb),
                ("0004.png", ch),
                ("0005.png", ww),
            ]
        )
        self.assertEqual(
            metrics["patterns_found"],
            ["crosshatch", "greyscale_10step", "multiburst", "smpte_bars", "white_window"],
        )
        self.assertTrue(metrics["greyscale_10step"]["monotonic"])
        self.assertEqual(metrics["white_window"]["overshoot_pct"], 0.0)
        self.assertEqual(len(matched), 5)

        report = {
            "dmesg_errors": 0,
            "clips": {
                "lightyears_patterns": {
                    "transport": {"rx_ok": True, "discarded_blocks": 0, "dnr_applied_ok": True},
                    "metrics": metrics,
                }
            },
        }
        ev_pass = evaluate_report(report, baseline=report)
        self.assertTrue(ev_pass["passed"], ev_pass)

        # Inject ringing overshoot > 2% and verify fail-closed detection.
        bad = json.loads(json.dumps(report))
        bad["clips"]["lightyears_patterns"]["metrics"]["white_window"]["overshoot_pct"] = 3.5
        ev_fail = evaluate_report(bad, baseline=report)
        self.assertFalse(ev_fail["passed"])
        failed_names = {c["name"] for c in ev_fail["checks"] if not c["passed"]}
        self.assertIn("lightyears_patterns.white_window.overshoot_pct", failed_names)

    def test_sarah_dnr_monotonic_and_stack_png(self) -> None:
        rng = np.random.default_rng(42)
        base = np.full((FRAME_H, FRAME_W, 3), 8.0, dtype=np.float32)
        base[180:540, 200:1080] = (30.0, 40.0, 55.0)
        # Arm edge with realistic multi-pixel gradient/detail across >10% of ROI
        ramp = np.linspace(40.0, 180.0, 30, dtype=np.float32)
        base[260:520, 620:650, :] = ramp[None, :, None]
        base[260:520, 650:730] = (180.0, 160.0, 150.0)
        base[260:520, 730:760, :] = ramp[::-1][None, :, None]
        noise = rng.normal(0.0, 1.0, size=(FRAME_H, FRAME_W, 3)).astype(np.float32)

        scales = {"off": 4.0, "low": 3.0, "med": 2.2, "high": 2.0}
        mode_frames = {}
        for mode, s in scales.items():
            img = base.copy()
            img[240:380, 260:420] = np.clip(img[240:380, 260:420] + noise[240:380, 260:420] * s, 0, 255)
            mode_frames[mode] = (f"{mode}.png", img)

        res = analyze_sarah_dnr(mode_frames)
        self.assertTrue(res["wall_hp_monotonic"])
        self.assertGreater(res["med_noise_reduction_pct"], 35.0)
        self.assertAlmostEqual(res["med_edge_retention_ratio"], 1.0, delta=0.05)

        with tempfile.TemporaryDirectory() as td:
            out_png = stack_vertical_png(
                [("Panel A", mode_frames["off"][1]), ("Panel B", mode_frames["med"][1])],
                Path(td) / "stack.png",
                crop_box=(240, 170, 1040, 550),
            )
            with Image.open(out_png) as im:
                self.assertEqual(im.size, (800, (380 + 26) * 2))


if __name__ == "__main__":
    unittest.main()
