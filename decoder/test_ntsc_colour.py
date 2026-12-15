import unittest
import numpy as np
from decoder.ntsc_colour import ideal_lines
from decoder.ntsc_fields import generate


class ColourTests(unittest.TestCase):
    def test_known_quadratures_and_line_phase(self):
        f=ideal_lines(); mask=f['active'][1:]
        np.testing.assert_allclose(f['composite'],f['y']+f['c'],atol=1e-13)
        np.testing.assert_allclose(f['c'][1:][mask],-f['c'][:-1][mask],atol=1e-10)
        # Fixture algebra, not an implemented decoder: identical adjacent content separates exactly.
        np.testing.assert_allclose(((f['composite'][1:]+f['composite'][:-1])/2)[mask],f['y'][1:][mask],atol=1e-10)
        self.assertGreater(np.max(f['i']),19); self.assertLess(np.min(f['i']),-19)
        self.assertGreater(np.max(f['q']),19); self.assertLess(np.min(f['q']),-19)

    def test_line_detail_exposes_naive_comb_error(self):
        f=ideal_lines(pattern='line_detail'); mask=f['active'][1:]
        naive=(f['composite'][1:]+f['composite'][:-1])/2
        self.assertGreater(np.sqrt(np.mean((naive[mask]-f['y'][1:][mask])**2)),5)

    def test_rf_truth_decomposition_and_warp(self):
        f=generate(fields=1,full_band_burst=True,chroma_pattern='bars',jitter_us=.65,rate_ppm=700)
        np.testing.assert_allclose(f['truth_ire'],f['y_with_burst_ire']+f['chroma_ire'],atol=1e-13)
        self.assertGreater(np.count_nonzero(f['active']),100000)
        self.assertTrue(np.isfinite(f['rf']).all())
        with self.assertRaises(ValueError): generate(chroma_pattern='PAL')
