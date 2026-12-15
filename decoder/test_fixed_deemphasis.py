import unittest
import numpy as np
from scipy import signal
from decoder.fixed_deemphasis import Filter, parameters, rounded_saturated, SCALE, COEFF_SCALE, MINIMUM, MAXIMUM
from decoder.video_deemphasis import coefficients


class FixedDeemphasisTests(unittest.TestCase):
    def test_coefficients_dc_stability_and_response(self):
        for system in ('NTSC', 'PAL'):
            b0, b1, c, settle = parameters(system)
            self.assertEqual(b0 + b1 + c, COEFF_SCALE)
            self.assertTrue(0 < c < COEFF_SCALE)
            self.assertTrue(0 < settle < 256)
            frequencies = np.linspace(0, 5.2e6, 4096)
            b, a = coefficients(system)
            _, ref = signal.freqz(b, a, worN=frequencies, fs=40e6)
            _, fixed = signal.freqz(np.array([b0, b1]) / COEFF_SCALE,
                                     [1, -c / COEFF_SCALE], worN=frequencies, fs=40e6)
            self.assertLess(np.max(abs(20 * np.log10(abs(fixed / ref)))), .001)

    def test_rounding_and_saturation(self):
        for acc, expected in ((65535, 0), (65536, 1), (-65536, 0), (-65537, -1)):
            self.assertEqual(rounded_saturated(acc), (expected, False))
        self.assertEqual(rounded_saturated((MAXIMUM + 1) * COEFF_SCALE), (MAXIMUM, True))
        self.assertEqual(rounded_saturated((MINIMUM - 1) * COEFF_SCALE), (MINIMUM, True))

    def test_settling_gap_and_reset(self):
        for system in ('NTSC', 'PAL'):
            f = Filter(system)
            for _ in range(f.settle):
                self.assertFalse(f.step(100 * SCALE)[1])
            self.assertTrue(f.step(100 * SCALE)[1])
            self.assertEqual(f.step(0, False), (0, False, False))
            self.assertEqual(f.x, 0)
            self.assertEqual(f.y, 0)
            self.assertFalse(f.step(100 * SCALE)[1])
            f.reset()
            self.assertEqual(f.step(100 * SCALE), Filter(system).step(100 * SCALE))
            with self.assertRaises(ValueError): f.step(MAXIMUM + 1)

    def test_tones_and_zero_input_limit_cycle(self):
        n = np.arange(12000)
        for system in ('NTSC', 'PAL'):
            b, a = coefficients(system)
            for frequency in (100000, 1000000, 3000000, 4433618.75):
                x = 30 + 100 * np.sin(2 * np.pi * frequency * n / 40e6)
                f = Filter(system)
                y = np.array([f.step(int(v))[0] for v in np.floor(x * SCALE + .5)]) / SCALE
                expected = signal.lfilter(b, a, x)
                self.assertLess(np.max(abs(y - expected)), .01)
            f = Filter(system)
            for _ in range(2000): f.step(MAXIMUM)
            for _ in range(2000): f.step(0)
            self.assertLessEqual(abs(f.y), 9)  # finite-word zero-input residual


if __name__ == '__main__':
    unittest.main()
