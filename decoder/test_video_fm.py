import unittest
import numpy as np
from decoder.video_fm import demodulate, synthesize, PARAMETERS


class VideoFMTests(unittest.TestCase):
    def test_independent_carrier_calibration(self):
        # No stimulus generator or shared parameter dictionary in this oracle.
        for system, hz, expected in [('NTSC', 8200000, 100000 * 140 / 1700000),
                                     ('PAL', 7200000, 12.5)]:
            codes = np.rint(511.5 + 400 * np.cos(2 * np.pi * hz * np.arange(65536) / 40000000))
            out = demodulate(codes, system=system)
            self.assertLess(abs(np.nanmean(out.ire) - expected), 0.03)

    def test_dc_levels_both_systems(self):
        for system in PARAMETERS:
            for level in (-40, 0, 50, 100):
                with self.subTest(system=system, level=level):
                    out = demodulate(synthesize(np.full(32768, level), system=system), system=system)
                    error = out.ire[out.valid] - level
                    self.assertLess(abs(np.mean(error)), 0.03)
                    self.assertLess(np.sqrt(np.mean(error**2)), 0.25)

    def test_modulation_and_interval_alignment(self):
        for system in PARAMETERS:
            level = 30 + 20 * np.sin(2 * np.pi * 100_000 * np.arange(65536) / 40_000_000)
            out = demodulate(synthesize(level, system=system), system=system, start_sample=12345)
            error = out.ire[out.valid] - level[:-1][out.valid]
            self.assertLess(np.sqrt(np.mean(error**2)), 0.3)
            self.assertEqual(out.sample_index[0], 12345)
            self.assertEqual(out.sample_index[-1], 12345 + len(level) - 2)

    def test_noise_is_repeatable_and_measurable(self):
        level = np.full(65536, 50)
        clean = synthesize(level, system='NTSC')
        noisy = synthesize(level, system='NTSC', noise_rms=0.015)
        np.testing.assert_array_equal(noisy, synthesize(level, system='NTSC', noise_rms=0.015))
        a, b = (demodulate(c, system='NTSC') for c in (clean, noisy))
        self.assertGreater(np.nanstd(b.ire), np.nanstd(a.ire) * 3)
        self.assertLess(abs(np.nanmean(b.ire) - 50), 0.2)

    def test_selected_tone_error_budgets(self):
        # Baseline regression budgets, not a complete LaserDisc bandwidth spec.
        for system in PARAMETERS:
            for tone, budget in ((1000000, 0.2), (3000000, 0.2), (4000000, 0.6)):
                with self.subTest(system=system, tone=tone):
                    level = 30 + 20 * np.sin(2 * np.pi * tone * np.arange(65536) / 40000000)
                    out = demodulate(synthesize(level, system=system), system=system)
                    error = out.ire[out.valid] - level[:-1][out.valid]
                    self.assertLess(np.sqrt(np.mean(error**2)), budget)

    def test_dropouts_invalidated_without_inventing_video(self):
        amplitude = np.full(65536, 0.8)
        amplitude[25000:35000] = 0
        out = demodulate(synthesize(np.zeros(65536), system='PAL', amplitude=amplitude), system='PAL')
        self.assertFalse(out.valid[26000:34000].any())
        self.assertTrue(np.isnan(out.ire[26000:34000]).all())
        self.assertGreater(out.valid[5000:15000].mean(), 0.99)

    def test_amplitude_changes_and_frequency_offset(self):
        for amplitude in (0.3, 0.8):
            out = demodulate(synthesize(np.zeros(32768), system='PAL', amplitude=amplitude,
                                       carrier_offset_hz=16000), system='PAL')
            self.assertLess(abs(np.nanmean(out.ire) - 2), 0.03)

    def test_edges_and_silence_are_not_valid(self):
        out = demodulate(np.full(32768, 512), system='NTSC')
        self.assertFalse(out.valid.any())
        out = demodulate(synthesize(np.zeros(32768), system='NTSC'), system='NTSC')
        self.assertFalse(out.valid[:2048].any())
        self.assertFalse(out.valid[-2048:].any())

    def test_bad_inputs_rejected(self):
        for codes in ([0, 1024] * 4000, [0, float('nan')] * 4000,
                      [0.5] * 8000, np.zeros((100, 100)), [1j] * 8000):
            with self.subTest(), self.assertRaises(ValueError):
                demodulate(codes, system='NTSC')
        for kwargs in ({'system': 'SECAM'}, {'system': 'PAL', 'taps': 128},
                       {'system': 'PAL', 'sample_rate': 0}, {'system': 'PAL', 'start_sample': -1}):
            with self.subTest(kwargs=kwargs), self.assertRaises(ValueError):
                demodulate(np.zeros(8000), **kwargs)


if __name__ == '__main__':
    unittest.main()
