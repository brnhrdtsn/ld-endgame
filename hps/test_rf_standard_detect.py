import math
import random
import struct
import unittest
import zlib

from hps.rf_standard_detect import (
    AutoStandardController,
    classify_ldrf_bytes,
    classify_lds10_bytes,
    classify_u16_samples,
)


def _synth_fm_u16(f_sync_mhz: float, f_active_mhz: float, line_samps: int, n_samples: int = 16384) -> list[int]:
    ph = 0.0
    out: list[int] = []
    for i in range(n_samples):
        f = f_sync_mhz if (i % line_samps) < 188 else f_active_mhz
        ph += 2.0 * math.pi * f / 40.0
        out.append(int(512 + 200 * math.sin(ph)) & 0x3FF)
    return out


def _pack_lds10(samples: list[int]) -> bytes:
    out = bytearray()
    for i in range(0, len(samples) - 3, 4):
        w = ((samples[i] & 0x3FF) << 30) | ((samples[i + 1] & 0x3FF) << 20) | ((samples[i + 2] & 0x3FF) << 10) | (samples[i + 3] & 0x3FF)
        out.extend(w.to_bytes(5, "big"))
    return bytes(out)


def _pack_ldrf(samples: list[int], session: int = 1) -> bytes:
    out = bytearray()
    seq = 0
    pos = 0
    while pos < len(samples):
        chunk = samples[pos : pos + 512]
        padded = (len(chunk) + 3) & ~3
        header = struct.pack("<6Q", (0x4C4452460001 << 16) | 1, session, seq, pos, len(chunk), 0)
        payload = bytearray()
        for s in chunk:
            payload.extend(struct.pack("<H", s & 0x3FF))
        for _ in range(padded - len(chunk)):
            payload.extend(b"\x00\x00")
        body = header + bytes(payload)
        crc = zlib.crc32(body) & 0xFFFFFFFF
        out.extend(body + struct.pack("<Q", crc))
        pos += len(chunk)
        seq += 1
    return bytes(out)


class RfStandardDetectTests(unittest.TestCase):
    def test_classifier_ntsc_pal_and_noise_invariants(self):
        # 100% black & 100% white NTSC
        r_nb = classify_u16_samples(_synth_fm_u16(7.60, 8.10, 2542))
        self.assertEqual(r_nb["standard"], "ntsc", r_nb)
        self.assertGreaterEqual(r_nb["confidence"], 0.85)
        self.assertGreater(r_nb["f_p5_mhz"], 7.40)

        r_nw = classify_u16_samples(_synth_fm_u16(7.60, 9.30, 2542))
        self.assertEqual(r_nw["standard"], "ntsc", r_nw)
        self.assertGreaterEqual(r_nw["confidence"], 0.85)

        # 100% black & 100% white PAL
        r_pb = classify_u16_samples(_synth_fm_u16(6.76, 7.10, 2560))
        self.assertEqual(r_pb["standard"], "pal", r_pb)
        self.assertGreaterEqual(r_pb["confidence"], 0.85)
        self.assertLess(r_pb["f_p5_mhz"], 6.95)

        r_pw = classify_u16_samples(_synth_fm_u16(6.76, 7.90, 2560))
        self.assertEqual(r_pw["standard"], "pal", r_pw)
        self.assertGreaterEqual(r_pw["confidence"], 0.85)

        # Idle ADC & flat white noise -> none
        rng = random.Random(7)
        r_idle = classify_u16_samples([512 + rng.randint(-2, 2) for _ in range(16384)])
        self.assertEqual(r_idle["standard"], "none", r_idle)

        r_noise = classify_u16_samples([max(0, min(1023, int(512 + rng.gauss(0, 80)))) for _ in range(16384)])
        self.assertEqual(r_noise["standard"], "none", r_noise)

    def test_ldrf_and_lds10_unpacking(self):
        pal_samps = _synth_fm_u16(6.76, 7.45, 2560)
        ntsc_samps = _synth_fm_u16(7.60, 8.60, 2542)

        r_ldrf = classify_ldrf_bytes(_pack_ldrf(pal_samps))
        self.assertEqual(r_ldrf["standard"], "pal", r_ldrf)

        r_lds = classify_lds10_bytes(_pack_lds10(ntsc_samps))
        self.assertEqual(r_lds["standard"], "ntsc", r_lds)

    def test_auto_standard_controller_hysteresis_steady_state_and_manual_hold(self):
        ctrl = AutoStandardController(confirm_hits=2, min_confidence=0.70, probe_interval_s=1.0, cooldown_s=10.0)
        pal_obs = {"standard": "pal", "confidence": 0.96, "f_p5_mhz": 6.78, "band_ratio_db": -20.0}
        ntsc_obs = {"standard": "ntsc", "confidence": 0.99, "f_p5_mhz": 7.64, "band_ratio_db": 24.0}
        none_obs = {"standard": "none", "confidence": 1.0, "f_p5_mhz": 0.0, "band_ratio_db": 0.0}

        # 1. Steady-state matching disc: verifies once on video_active=True, then ZERO probes!
        self.assertTrue(ctrl.should_probe(enabled=True, video_active=True, now=10.0))
        self.assertIsNone(ctrl.observe(ntsc_obs, active_is_pal=False, preferred_ntsc_core="direct480", video_active=True, now=10.0))
        self.assertFalse(ctrl.should_probe(enabled=True, video_active=True, now=20.0))
        self.assertFalse(ctrl.should_probe(enabled=True, video_active=True, now=60.0))

        # 2. Disc ejected (video_active=False) -> probing resumes on unlocked signal; PAL requires 2 hits
        self.assertTrue(ctrl.should_probe(enabled=True, video_active=False, now=65.0))
        self.assertIsNone(ctrl.observe(none_obs, active_is_pal=False, preferred_ntsc_core="direct480", video_active=False, now=65.0))

        self.assertTrue(ctrl.should_probe(enabled=True, video_active=False, now=67.0))
        self.assertIsNone(ctrl.observe(pal_obs, active_is_pal=False, preferred_ntsc_core="direct480", video_active=False, now=67.0))
        # Throttle enforces probe_interval_s
        self.assertFalse(ctrl.should_probe(enabled=True, video_active=False, now=67.4))
        # Second agreeing PAL hit triggers switch to 'pal'
        self.assertTrue(ctrl.should_probe(enabled=True, video_active=False, now=68.5))
        self.assertEqual(
            ctrl.observe(pal_obs, active_is_pal=False, preferred_ntsc_core="direct480", video_active=False, now=68.5),
            "pal",
        )

        # 3. Cooldown suppresses probing for 10 s after switch
        self.assertFalse(ctrl.should_probe(enabled=True, video_active=False, now=72.0))
        self.assertTrue(ctrl.should_probe(enabled=True, video_active=False, now=79.0))

        # 4. NTSC disc inserted while on PAL -> switches back to remembered preferred_ntsc_core='direct480'!
        self.assertIsNone(ctrl.observe(ntsc_obs, active_is_pal=True, preferred_ntsc_core="direct480", video_active=False, now=79.0))
        self.assertTrue(ctrl.should_probe(enabled=True, video_active=False, now=81.0))
        self.assertEqual(
            ctrl.observe(ntsc_obs, active_is_pal=True, preferred_ntsc_core="direct480", video_active=False, now=81.0),
            "direct480",
        )

        # 5. Manual core override holds off auto-switching until disc is stopped (video_active=False)
        ctrl.reset_for_switch(now=100.0, manual=True)
        self.assertFalse(ctrl.should_probe(enabled=True, video_active=True, now=120.0))
        # Disc stops -> clears manual hold
        self.assertTrue(ctrl.should_probe(enabled=True, video_active=False, now=125.0))

    def test_rf_diagnostics_spectrum_waveform_and_vectorscope_when_native_present(self):
        from hps.rf_diagnostics import _get_diag_lib, analyze_rf_diag_ldrf, analyze_rf_diag_lds10, analyze_rf_diag_u16

        if _get_diag_lib() is None:
            self.skipTest("native librf_std_detect.so not built on this host")

        # Synthesize 12 full NTSC lines with -40 IRE sync, 0 IRE blanking, 20 IRE burst, +75 IRE active
        line_n = 2542
        total_n = 32768
        f_sc = 3.5795454545
        ph = 0.0
        samps = []
        for i in range(total_n):
            pos = i % line_n
            if pos < 188:
                ire = -40.0
            elif 216 <= pos < 308:
                ire = -20.0 * math.sin(2.0 * math.pi * f_sc * i / 40.0)
            elif pos < 400:
                ire = 0.0
            else:
                # 75% Red bar (U=-10.2, V=+42.7) on +50 IRE luma
                ang = 2.0 * math.pi * f_sc * i / 40.0
                ire = 50.0 - 10.2 * math.sin(ang) + 42.7 * math.cos(ang)
            f_mhz = 8.10 + 0.012 * ire
            ph += 2.0 * math.pi * f_mhz / 40.0
            samps.append(int(512 + 200 * math.sin(ph)) & 0x3FF)

        d = analyze_rf_diag_u16(samps, std_hint="auto")
        self.assertIsNotNone(d)
        self.assertEqual(d["active_std"], "ntsc")
        self.assertGreaterEqual(d["lines_aligned"], 8)
        self.assertEqual(len(d["spec_db"]), 256)
        self.assertEqual(len(d["wave_mean"]), 320)
        self.assertTrue(d["metrics"]["burst_locked"])
        self.assertLess(d["metrics"]["sync_tip_ire"], -30.0)
        self.assertGreater(d["metrics"]["video_cnr_db"], 25.0)
        self.assertGreater(d["vec_max"], 0)
        self.assertGreater(len(d["vec_pts"]), 0)
        # Verify 10-bit ADC headroom & clipping telemetry + advisor notes
        self.assertGreaterEqual(d["metrics"]["adc_min"], 300)
        self.assertLessEqual(d["metrics"]["adc_max"], 725)
        self.assertAlmostEqual(d["metrics"]["adc_clip_pct"], 0.0)
        self.assertGreater(d["metrics"]["adc_fill_pct"], 35.0)
        self.assertTrue(any("headroom optimal" in a["text"].lower() for a in d["advisor"]), d["advisor"])

        # Synthetic clipped signal triggers crit clipping advisor
        clipped = [0 if (i % 10 == 0) else 1023 if (i % 10 == 5) else s for i, s in enumerate(samps[:16384])]
        dc = analyze_rf_diag_u16(clipped, std_hint="ntsc")
        self.assertGreater(dc["metrics"]["adc_clip_pct"], 10.0)
        self.assertTrue(any(a["level"] == "crit" and "clipping" in a["text"].lower() for a in dc["advisor"]), dc["advisor"])

        # Also verify LDRF and LDS10 entrypoints round-trip cleanly
        d_ldrf = analyze_rf_diag_ldrf(_pack_ldrf(samps[:16384]), std_hint="ntsc")
        self.assertEqual(d_ldrf["active_std"], "ntsc")
        d_lds = analyze_rf_diag_lds10(_pack_lds10(samps[:16384]), std_hint="ntsc")
        self.assertEqual(d_lds["active_std"], "ntsc")


if __name__ == "__main__":
    unittest.main()
