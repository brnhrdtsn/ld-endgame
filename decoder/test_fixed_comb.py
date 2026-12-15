import unittest
import numpy as np
from decoder.fixed_ntsc_comb import coefficients, separate
from decoder.ntsc_comb import separate as floating
from decoder.benchmark_ntsc_comb import ideal_cases


class FixedCombTests(unittest.TestCase):
    def test_exact_dc_and_signed_rails(self):
        b, l = coefficients()
        self.assertEqual(b.sum(), 0)
        self.assertEqual(l.sum(), 1 << 17)
        for level in (-(1 << 23), (1 << 23)-1, 50*4096):
            x = np.full((3, 910), level, np.int64)
            r = separate(x, np.ones_like(x, bool), np.ones(3, bool))
            np.testing.assert_array_equal(r['y'] + r['c'], x)
            self.assertTrue(np.all(r['c'][:, 16:-16] == 0))
            self.assertTrue(np.all(r['y'][:, 16:-16] == level))
            self.assertLess(np.max(abs(r['y'])), 1 << 31)

    def test_invalid_support_blocks_both_line_pairs(self):
        x = np.full((4, 910), 50*4096, np.int64)
        good = np.ones_like(x, bool); good[1, 200] = False
        r = separate(x, good, np.ones(4, bool), mode=1)
        self.assertFalse(r['valid'][1, 184:217].any())
        self.assertTrue(r['valid'][1, 183] and r['valid'][1, 217])
        self.assertFalse(r['weight'][:3].any())
        self.assertTrue(np.all(r['weight'][3, 16:-16] == 4096))
        np.testing.assert_array_equal(r['y'] + r['c'], np.where(good, x, 0))

    def test_ideal_truth_quantization_and_modes(self):
        for name, f in ideal_cases():
            x = np.floor(f['composite']*4096+.5).astype(np.int64)
            for mode, label in enumerate(('notch', 'comb2d', 'adaptive2d')):
                with self.subTest(pattern=name, mode=label):
                    r = separate(x, f['valid'], f['pairs'], mode)
                    ref = floating(x/4096, f['valid'], f['pairs'], mode=label)
                    self.assertLess(np.max(abs(r['y'][r['valid']]/4096-ref.y[r['valid']])), .005)
                    np.testing.assert_array_equal(r['y']+r['c'], np.where(f['valid'], x, 0))
