#!/usr/bin/env python3
"""Unit tests for Phase 1 A1 pure-Python RF dispersion & MTF equalizer solver."""

from __future__ import annotations

import cmath
import math
import unittest

from hps import rf_eq_solver as eq


class TestRfEqSolver(unittest.TestCase):
    def test_identity_when_zero_dispersion_and_flat_mtf(self) -> None:
        taps_q14 = eq.design_rf_eq7_taps(0.0, 0.0)
        self.assertEqual(len(taps_q14), 14)
        taps = [complex(taps_q14[2 * k] / 16384.0, taps_q14[2 * k + 1] / 16384.0) for k in range(7)]
        for f_mhz in (4.52, 6.0, 8.10, 10.0, 11.68):
            h = eq.eval_fir_response(taps, f_mhz * 1e6)
            self.assertAlmostEqual(abs(h), 1.0, places=3)
            self.assertAlmostEqual(math.degrees(cmath.phase(h)), 0.0, delta=0.1)

    def test_cancels_45deg_dispersion_and_mtf_slope(self) -> None:
        # Realistic disc: -18 dB upper sideband rolloff, -54 deg dispersion (like ES2)
        taps_q14 = eq.design_rf_eq7_taps(-18.0, -54.0, phase_gain=1.0, mtf_gain=0.40, max_mtf_boost_db=3.8)
        taps = [complex(taps_q14[2 * k] / 16384.0, taps_q14[2 * k + 1] / 16384.0) for k in range(7)]
        h_m1 = eq.eval_fir_response(taps, eq.F0_HZ - eq.FSC_HZ)
        h_0 = eq.eval_fir_response(taps, eq.F0_HZ)
        h_p1 = eq.eval_fir_response(taps, eq.F0_HZ + eq.FSC_HZ)
        # Check unity & zero phase at carrier 8.10 MHz
        self.assertAlmostEqual(abs(h_0), 1.0, places=3)
        self.assertAlmostEqual(math.degrees(cmath.phase(h_0)), 0.0, delta=0.2)
        # Phase closure of equalizer should be ~+54 deg (cancelling -54 deg channel!)
        closure_deg = math.degrees(cmath.phase(h_p1 * h_m1 * (h_0.conjugate() ** 2)))
        self.assertAlmostEqual(closure_deg, 54.0, delta=2.5)
        # MTF tilt across 2*fsc should be capped near +3.8 dB
        tilt_db = 20.0 * math.log10(abs(h_p1) / abs(h_m1))
        self.assertAlmostEqual(tilt_db, 3.8, delta=0.35)
        # Out-of-band / overall peak gain stays safely bounded
        for f_mhz in (3.0, 5.0, 8.1, 12.5, 14.0):
            self.assertLess(abs(eq.eval_fir_response(taps, f_mhz * 1e6)), 1.6)

    def test_parse_sysfs_and_auto_controller_hysteresis(self) -> None:
        # Synthetic -10 dB, -45 deg burst telemetry
        raw = "0 0 1 100000 500000 10000 14142 -14142\n"
        tel1 = eq.parse_video_rf_eq_sysfs(raw)
        self.assertTrue(tel1.valid)
        self.assertAlmostEqual(tel1.rho_db, -10.0, delta=0.05)
        self.assertAlmostEqual(tel1.dphi_deg, -45.0, delta=0.1)

        ctrl = eq.RfEqAutoController()
        cmd1 = ctrl.step(tel1)
        self.assertIsNotNone(cmd1)
        assert cmd1 is not None
        self.assertTrue(cmd1.startswith("apply "))
        self.assertEqual(len(cmd1.split()), 15)
        self.assertTrue(ctrl.locked)

        # Same seq -> no redundant write
        self.assertIsNone(ctrl.step(tel1))

        # Tiny drift (< hysteresis) on next seq -> no redundant write
        tel2 = eq.parse_video_rf_eq_sysfs("1 1 2 100000 500000 10100 14200 -14080\n")
        self.assertIsNone(ctrl.step(tel2))

        # Large drift (disc changed to -18 dB, -55 deg) -> triggers update
        for s in range(3, 8):
            tel_new = eq.parse_video_rf_eq_sysfs(f"1 1 {s} 100000 500000 1585 3500 -5000\n")
            cmd = ctrl.step(tel_new)
            if cmd is not None:
                break
        else:
            self.fail("Expected controller to re-solve taps after large drift")

        # Pipeline reset (seq rolls back to 1 with identical rho/dPhi) -> MUST re-upload taps!
        tel_rst = eq.parse_video_rf_eq_sysfs("1 1 1 100000 500000 1585 3500 -5000\n")
        cmd_rst = ctrl.step(tel_rst)
        self.assertIsNotNone(cmd_rst)
        assert cmd_rst is not None
        self.assertTrue(cmd_rst.startswith("apply "))

        # Signal loss (p_0 = 0) -> cleanly disengages after loss_timeout_polls
        disengaged = False
        for _ in range(6):
            tel_lost = eq.parse_video_rf_eq_sysfs("1 1 2 0 0 0 0 0\n")
            cmd = ctrl.step(tel_lost)
            if cmd == "0":
                disengaged = True
                break
        self.assertTrue(disengaged)
        self.assertFalse(ctrl.locked)

    def test_rho_db_to_b5_slope(self) -> None:
        self.assertEqual(eq.rho_db_to_b5_slope(0.5), 1)
        self.assertEqual(eq.rho_db_to_b5_slope(-2.7), 1)
        self.assertEqual(eq.rho_db_to_b5_slope(-8.0), 4)
        self.assertEqual(eq.rho_db_to_b5_slope(-14.8), 7)
        self.assertEqual(eq.rho_db_to_b5_slope(-18.0), 9)
        self.assertEqual(eq.rho_db_to_b5_slope(-30.0), 12)
        self.assertEqual(eq.rho_db_to_b5_slope(float("nan")), 1)

    def test_exact_rtl_coherence_scaling_and_seq_wraparound(self) -> None:
        # Exact RTL scaling: 256 bursts, |J_0|=256 -> p_0 = 256*(256^2>>4) = 1,048,576 -> p_0/2^24 = 0.0625
        # With p_m1=100000, p_p1=10000 -> denom = 31622.78 -> b_ideal = 1976.42.
        # At 50% true coherence (b_mag = 988.2), must report ~0.50 and stay valid!
        tel_lo = eq.parse_video_rf_eq_sysfs("0 0 1 100000 1048576 10000 699 -699\n")
        self.assertTrue(tel_lo.valid)
        self.assertAlmostEqual(tel_lo.coherence, 0.50, delta=0.02)

        # At |J_0|=384 -> p_0 = 2,359,296 -> p_0/2^24 = 0.140625 -> b_ideal = 4446.95
        # At 100% coherence (b_mag = 4447), must report ~1.00 (not 0.40!).
        tel_hi = eq.parse_video_rf_eq_sysfs("0 0 1 100000 2359296 10000 3145 -3145\n")
        self.assertTrue(tel_hi.valid)
        self.assertAlmostEqual(tel_hi.coherence, 1.00, delta=0.01)

        # Normal 16-bit seq wraparound (65535 -> 0 -> 1) must NOT trigger spurious tap re-commit!
        ctrl = eq.RfEqAutoController()
        tel_pre = eq.parse_video_rf_eq_sysfs("0 0 65535 100000 2359296 10000 3145 -3145\n")
        self.assertIsNotNone(ctrl.step(tel_pre))
        self.assertTrue(ctrl.locked)
        tel_wrap = eq.parse_video_rf_eq_sysfs("1 1 0 100000 2359296 10000 3145 -3145\n")
        self.assertIsNone(ctrl.step(tel_wrap))
        self.assertTrue(ctrl.locked)
        tel_wrap1 = eq.parse_video_rf_eq_sysfs("1 1 1 100000 2359296 10000 3145 -3145\n")
        self.assertIsNone(ctrl.step(tel_wrap1))
        self.assertTrue(ctrl.locked)

if __name__ == "__main__":
    unittest.main()
