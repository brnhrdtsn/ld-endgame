"""Unit tests for hardware video health parsing, Auto NTSC-J/US setup, and Disc Health logger."""
import csv
import io
import json
import unittest

from hps.disc_health import AutoIre0Controller, DiscHealthLogger, parse_video_doc_sysfs, parse_video_health_sysfs


class ParseVideoHealthTests(unittest.TestCase):
    def test_valid_us_ntsc_and_ntsc_j_and_negative_pedestal(self):
        us = parse_video_health_sysfs("1 30 0 24 0 2 1234\n")
        self.assertEqual(us["ped_valid"], True)
        self.assertAlmostEqual(us["ped_min_ire"], 7.5)
        self.assertEqual(us["bin0_blocks"], 0)
        self.assertEqual(us["bin75_blocks"], 192)
        self.assertEqual(us["avi_wide"], False)
        self.assertEqual(us["avi_label"], "4:3 BT.601")
        self.assertEqual(us["do_sev"], 2)
        self.assertEqual(us["do_runs"], 1234)

        jp = parse_video_health_sysfs("1 -2 28 0 1 15 65535\n")
        self.assertAlmostEqual(jp["ped_min_ire"], -0.5)
        self.assertEqual(jp["avi_wide"], True)
        self.assertEqual(jp["avi_label"], "16:9 BT.601")
        self.assertEqual(jp["do_sev"], 15)
        self.assertEqual(jp["do_runs"], 65535)

    def test_rejects_malformed_or_out_of_range(self):
        for bad in (
            "",
            "1 30 0 24 0 2",
            "2 30 0 24 0 2 10",
            "1 128 0 24 0 2 10",
            "1 -129 0 24 0 2 10",
            "1 30 32 24 0 2 10",
            "1 30 0 24 2 2 10",
            "1 30 0 24 0 16 10",
            "1 30 0 24 0 2 65536",
            "abc",
        ):
            self.assertIsNone(parse_video_health_sysfs(bad), msg=f"Should reject {bad!r}")


class AutoIre0ControllerTests(unittest.TestCase):
    def test_detects_ntsc_j_then_holds_on_bright_scenes_then_switches_to_us(self):
        ctrl = AutoIre0Controller(confirm_polls=4, min_blocks_raw=4)
        jp = parse_video_health_sysfs("1 1 20 0 0 0 0")
        us = parse_video_health_sysfs("1 30 0 20 0 0 0")
        bright = parse_video_health_sysfs("1 80 0 0 0 0 0")

        # 3 polls not enough yet
        for _ in range(3):
            self.assertIsNone(ctrl.observe(jp, current_ire0=0))
            self.assertEqual(ctrl.state, "checking_j")
        # 4th consecutive poll triggers 0 IRE switch
        self.assertEqual(ctrl.observe(jp, current_ire0=0), 1)
        self.assertEqual(ctrl.state, "ntsc_j")
        self.assertEqual(ctrl.detected, 1)

        # Already at 1 -> returns None
        self.assertIsNone(ctrl.observe(jp, current_ire0=1))

        # Bright scenes must NEVER flip back to US NTSC!
        for _ in range(10):
            self.assertIsNone(ctrl.observe(bright, current_ire0=1))
            self.assertEqual(ctrl.state, "bright_hold")
            self.assertEqual(ctrl.detected, 1)

        # 4 consecutive US 7.5 IRE fields switch cleanly back to 0
        for _ in range(3):
            self.assertIsNone(ctrl.observe(us, current_ire0=1))
        self.assertEqual(ctrl.observe(us, current_ire0=1), 0)
        self.assertEqual(ctrl.state, "us_ntsc")
        self.assertEqual(ctrl.detected, 0)

    def test_ignores_invalid_or_missing_health(self):
        ctrl = AutoIre0Controller(confirm_polls=2)
        invalid = parse_video_health_sysfs("0 0 25 0 0 0 0")
        for _ in range(5):
            self.assertIsNone(ctrl.observe(invalid, current_ire0=0))
            self.assertEqual(ctrl.state, "waiting")
        self.assertIsNone(ctrl.observe(None, current_ire0=0))


class DiscHealthLoggerTests(unittest.TestCase):
    def test_wrap_safe_dropout_counter_chapters_and_exports(self):
        log = DiscHealthLogger(max_samples=100)
        log.reset(now=100.0, wall_time=1700000000.0)

        h0 = parse_video_health_sysfs("1 30 0 24 0 1 65530")
        h1 = parse_video_health_sysfs("1 30 0 24 0 3 10")   # 16-bit wrap: +16 runs over 1.0s
        h2 = parse_video_health_sysfs("1 29 0 22 1 0 12")   # +2 runs over 2.0s -> 1.0/s

        log.observe(
            now=100.0, wall_time=1700000000.0, health=h0,
            phase2={"b5_noise_ire": 1.25, "yc_shift_px": -0.25},
            rf_eq={"valid": True, "rho_db": -2.4, "dphi_deg": 4.1},
            vbi={"chapter": 1, "timecode": "00:01:00"},
            deint={"bwdif_fallbacks": 5},
            audio={"source": "digital", "errors": 0},
        )
        log.observe(
            now=101.0, wall_time=1700000001.0, health=h1,
            phase2={"b5_noise_ire": 2.0, "yc_shift_px": -0.25},
            rf_eq={"valid": True, "rho_db": -3.0, "dphi_deg": 5.0},
            vbi={"chapter": 1, "timecode": "00:01:01"},
            deint={"bwdif_fallbacks": 6},
            audio={"source": "digital", "errors": 1},
        )
        log.observe(
            now=103.0, wall_time=1700000003.0, health=h2,
            phase2={"b5_noise_ire": 1.5, "yc_shift_px": 0.0},
            rf_eq={"valid": False, "rho_db": 0.0, "dphi_deg": 0.0},
            vbi={"chapter": 2, "frame": 1234},
            deint={"bwdif_fallbacks": 6},
            audio={"source": "analog", "errors": 0},
        )

        s = log.summary()
        self.assertEqual(s["samples"], 3)
        self.assertEqual(s["total_dropouts"], 18)
        self.assertAlmostEqual(s["dropouts_per_sec"], 1.0)
        self.assertAlmostEqual(s["peak_dropouts_per_sec"], 16.0)
        self.assertEqual(s["max_dropout_severity"], 3)
        self.assertEqual(s["chapters_logged"], 2)
        self.assertAlmostEqual(s["max_noise_ire"], 2.0)

        rep = json.loads(log.to_json())
        self.assertEqual(rep["format"], "ld-endgame-disc-health-v1")
        self.assertEqual(len(rep["chapters"]), 2)
        self.assertEqual(rep["chapters"][0]["chapter"], "Ch 01")
        self.assertEqual(rep["chapters"][0]["dropouts"], 16)
        self.assertEqual(rep["chapters"][1]["chapter"], "Ch 02")
        self.assertEqual(rep["chapters"][1]["first_position"], "F01234")

        rows = list(csv.DictReader(io.StringIO(log.to_csv())))
        self.assertEqual(len(rows), 3)
        self.assertEqual(rows[1]["dropouts_delta"], "16")
        self.assertEqual(rows[2]["position"], "F01234")

        log.reset(now=200.0, wall_time=1700000100.0)
        self.assertEqual(log.summary()["samples"], 0)
        self.assertEqual(log.summary()["total_dropouts"], 0)

    def test_hardware_counter_reset_and_idle_pause_do_not_spike_dropouts(self):
        log = DiscHealthLogger(max_samples=100)
        log.reset(now=10.0, wall_time=1700000000.0)
        log.observe(now=10.0, wall_time=1700000000.0, health=parse_video_health_sysfs("1 30 0 24 0 0 3"))
        # Pipeline reset clears hardware counter 3 -> 0 (must NOT report 65533!)
        log.observe(now=11.0, wall_time=1700000001.0, health=parse_video_health_sysfs("1 30 0 24 0 0 0"))
        self.assertEqual(log.summary()["total_dropouts"], 0)
        self.assertEqual(log.summary()["peak_dropouts_per_sec"], 0.0)
        # Idle pause does not add fake samples and resets baseline cleanly
        log.pause_idle(parse_video_health_sysfs("0 127 0 0 0 0 0"), now=12.0)
        self.assertEqual(log.summary()["samples"], 2)
        log.observe(now=13.0, wall_time=1700000003.0, health=parse_video_health_sysfs("1 30 0 24 0 1 5"))
        self.assertEqual(log.summary()["total_dropouts"], 5)
        self.assertEqual(log.summary()["samples"], 3)

    def test_cav_frame_key_recorded_in_disc_health_exports(self):
        log = DiscHealthLogger()
        log.observe(
            now=10.0,
            wall_time=1700000000.0,
            health=parse_video_health_sysfs("1 30 0 24 0 0 0"),
            vbi={"chapter": 3, "cav_frame": 12345, "timecode": None},
        )
        rep = log.report_dict()
        self.assertEqual(rep["samples"][0]["position"], "F12345")
        self.assertEqual(rep["chapters"][0]["first_position"], "F12345")
        self.assertIn("F12345", log.to_csv())

    def test_video_doc_parsing_wrap_and_rescue_telemetry(self):
        d0 = parse_video_doc_sysfs("1 1 65530 10\n")
        self.assertEqual(d0, dict(requested=1, applied=1, temp_units=65530, spat_units=10))
        self.assertEqual(parse_video_doc_sysfs("2 0 0 65535"), dict(requested=2, applied=0, temp_units=0, spat_units=65535))
        for bad in ("", "1 1 0", "3 1 0 0", "1 3 0 0", "1 1 -1 0", "1 1 0 65536", "x y z w"):
            self.assertIsNone(parse_video_doc_sysfs(bad), msg=f"Should reject {bad!r}")

        log = DiscHealthLogger(max_samples=100)
        log.reset(now=100.0, wall_time=1700000000.0)
        # First sample establishes baseline (0 px/s)
        log.observe(now=100.0, wall_time=1700000000.0, doc=parse_video_doc_sysfs("1 1 65530 10"))
        # 16-bit wrap on temp (+10 units = 160 px), +5 units on spat (= 80 px) over 1.0 s -> 66.7% 3D
        log.observe(now=101.0, wall_time=1700000001.0, doc=parse_video_doc_sysfs("1 1 4 15"))
        s = log.summary()
        self.assertEqual(s["doc_total_temp_px"], 160)
        self.assertEqual(s["doc_total_spat_px"], 80)
        self.assertAlmostEqual(s["doc_temp_px_per_sec"], 160.0)
        self.assertAlmostEqual(s["doc_spat_px_per_sec"], 80.0)
        self.assertAlmostEqual(s["doc_temp_pct"], 66.7)

        # Pipeline reset clears counters (4 -> 1, 15 -> 2): must NOT wrap to 65533!
        log.observe(now=102.0, wall_time=1700000002.0, doc=parse_video_doc_sysfs("1 1 1 2"))
        s2 = log.summary()
        self.assertEqual(s2["doc_total_temp_px"], 176)
        self.assertEqual(s2["doc_total_spat_px"], 112)

        # Idle pause resets DOC baseline cleanly
        log.pause_idle(doc=parse_video_doc_sysfs("1 1 100 200"), now=103.0)
        log.observe(now=104.0, wall_time=1700000004.0, doc=parse_video_doc_sysfs("1 1 102 201"))
        s3 = log.summary()
        self.assertEqual(s3["doc_total_temp_px"], 208)
        self.assertEqual(s3["doc_total_spat_px"], 128)

        # Verify CSV & JSON contain DOC columns
        rows = list(csv.DictReader(io.StringIO(log.to_csv())))
        self.assertEqual(rows[1]["doc_temp_px_per_sec"], "160.0")
        self.assertEqual(rows[1]["doc_spat_px_per_sec"], "80.0")
        rep = json.loads(log.to_json())
        self.assertEqual(rep["summary"]["doc_total_temp_px"], 208)


if __name__ == "__main__":
    unittest.main()
