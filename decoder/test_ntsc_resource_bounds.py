"""Guard the full-range proofs used to narrow and fold the RTL arithmetic."""
import unittest
import numpy as np
from decoder.fixed_ntsc_comb import coefficients as comb_coefficients
from decoder.fixed_ntsc_rgb import coefficients as rgb_coefficients


class ResourceBoundsTests(unittest.TestCase):
    def test_folded_filter_assumptions(self):
        band, low = comb_coefficients()
        for taps in (band, low, rgb_coefficients()):
            np.testing.assert_array_equal(taps, taps[::-1])
        np.testing.assert_array_equal(band[1::2], 0)

    def test_comb_sum_fits_signed_26_for_full_input_range(self):
        band, _ = comb_coefficients()
        # Triangle inequality includes arbitrary rail patterns, not just video.
        bound = ((1 << 23) * sum(abs(int(c)) for c in band) + 65536) // 131072
        self.assertLess(2 * bound, 1 << 25)

    def test_adaptive_numerator_narrowing_is_exact(self):
        costs = np.arange(73729, 221184, dtype=np.int64)
        numerator = 221184 - costs + 18
        self.assertGreaterEqual(int(numerator.min()), 0)
        self.assertLess(int(numerator.max()), 1 << 18)
        np.testing.assert_array_equal((numerator & ((1 << 18) - 1)) // 36,
                                      numerator // 36)


if __name__ == '__main__':
    unittest.main()
