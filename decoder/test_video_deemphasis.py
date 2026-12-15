import unittest
import numpy as np
from scipy import signal
from decoder.video_deemphasis import coefficients, apply, TIME_CONSTANTS
from decoder.composite_stimulus import generate, FORMATS
from decoder.video_fm import demodulate
from decoder.benchmark_composite import measure


class DeemphasisTests(unittest.TestCase):
    def test_response_against_independent_transfer_equation(self):
        fs = 40000000
        for system, (tz, tp) in TIME_CONSTANTS.items():
            b, a = coefficients(system)
            self.assertLess(abs(a[1]), 1)
            self.assertAlmostEqual(sum(b) / sum(a), 1)
            frequencies = np.array([0, 100000, 1000000, 3000000, 4433618.75])
            _, measured = signal.freqz(b, a, worN=frequencies, fs=fs)
            # Evaluate warped analog transfer directly, without coefficient generation.
            s = 1j * 2 * fs * np.tan(np.pi * frequencies / fs)
            expected = (1 + s / (2 * fs * np.tan(1 / (2 * fs * tz)))) / (1 + s / (2 * fs * np.tan(1 / (2 * fs * tp))))
            np.testing.assert_allclose(measured, expected, atol=1e-13)

    def test_dc_and_invalid_gap_recovery(self):
        x = np.full(4000, 50.0)
        x[1500:1600] = np.nan
        for system in TIME_CONSTANTS:
            y, valid = apply(x, system=system)
            self.assertFalse(valid[1500:1600].any())
            self.assertFalse(valid[1600])
            self.assertTrue(valid[2000:].all())
            np.testing.assert_allclose(y[valid], 50, atol=0.0001)

    def test_preemphasis_inverse(self):
        x = np.random.default_rng(42).normal(size=10000)
        for system in TIME_CONSTANTS:
            b, a = coefficients(system, inverse=True)
            y, valid = apply(signal.lfilter(b, a, x), system=system)
            np.testing.assert_allclose(y[valid], x[valid], atol=1e-12)

    def test_line_timing_no_accumulating_roundoff(self):
        fixture = generate('NTSC', lines=100)
        first = np.flatnonzero(np.diff(fixture['line'])) + 1
        expected = np.arange(1, 100) * FORMATS['NTSC'].line_seconds * 40000000
        self.assertLess(np.max(abs(first - expected)), 1.00001)

    def test_rf_chain_grayscale_and_sync(self):
        for system in FORMATS:
            fixture = generate(system)
            fm = demodulate(fixture['rf'], system=system, cutoff_hz=5200000)
            y, good = apply(fm.ire, valid=fm.valid, system=system)
            local = fixture['local_seconds']
            # Flat interiors avoid deliberately bandlimited step transitions.
            sync = good & (local > 1e-6) & (local < 3.7e-6)
            self.assertLess(abs(np.mean(y[sync]) - FORMATS[system].sync_ire), 0.5)
            for level in (0, 20, 40, 60, 80, 100):
                plateau = good & fixture['active'] & (abs(fixture['truth_ire'] - level) < 0.001)
                self.assertGreater(plateau.sum(), 100)
                self.assertLess(abs(np.mean(y[plateau]) - level), 0.5)

    def test_bad_parameters(self):
        for system, fs in [('SECAM', 40000000), ('PAL', 0), ('PAL', float('nan')), ('NTSC', 1000000)]:
            with self.assertRaises(ValueError): coefficients(system, fs)
        with self.assertRaises(ValueError): apply([1, np.nan], system='PAL', valid=[True, True])
        with self.assertRaises(ValueError): apply([1, 2], system='PAL', valid=[True])

    def test_recovered_sync_and_burst_clean_and_noisy(self):
        for system in FORMATS:
            for noise in (0., .015):
                with self.subTest(system=system, noise=noise):
                    fixture = generate(system, noise_rms=noise)
                    fm = demodulate(fixture['rf'], system=system, cutoff_hz=5200000)
                    y, valid = apply(fm.ire, valid=fm.valid, system=system)
                    result = measure(fixture, y, valid, system)
                    self.assertEqual(result['fall_edge_count'], 31)
                    self.assertEqual(result['rise_edge_count'], 31)
                    self.assertEqual(result['burst_lines'], 31)
                    self.assertLess(abs(result['blanking_bias_ire']), .5)
                    self.assertLess(abs(result['sync_bias_ire']), .5)
                    self.assertLess(max(abs(v) for v in result['grayscale_bias_ire'].values()), .5)
                    self.assertLess(result['rms_error_ire'], 1.5 if noise else .2)
                    for edge in ('fall', 'rise'):
                        self.assertLess(result[edge + '_edge_max_error_ns'], 12 if noise else 2)
                    self.assertLess(result['burst_gain_db_max_abs'], 1 if noise else .05)
                    self.assertLess(result['burst_phase_degrees_max_abs'], 5 if noise else .3)

    def test_timing_measurement_preserves_known_delay(self):
        fixture = generate('NTSC')
        truth = fixture['truth_ire']
        valid = np.ones(truth.shape, dtype=bool)
        valid[:2048] = valid[-2048:] = False
        result = measure(fixture, np.roll(truth, 2), valid, 'NTSC')
        self.assertAlmostEqual(result['fall_edge_max_error_ns'], 50, places=6)
        self.assertAlmostEqual(result['rise_edge_max_error_ns'], 50, places=6)


if __name__ == '__main__':
    unittest.main()
