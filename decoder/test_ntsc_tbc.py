import unittest
import hashlib
import numpy as np
from decoder.ntsc_tbc import correct, interpolate, refine_edge, LINE_SAMPLES, OUTPUT_SAMPLES
from decoder.ntsc_fields import generate
from decoder.ntsc_sync import recover
from decoder.video_fm import demodulate
from decoder.video_deemphasis import apply


class NtscTbcTests(unittest.TestCase):
    def test_full_band_burst_and_legacy_fixture(self):
        legacy = generate()
        self.assertEqual(hashlib.sha256(legacy['rf'].astype('<u2').tobytes()).hexdigest(),
                         '0b680be6037d507f416022c22ebb5a33c81dcca696348663cfaa4702bc6a6b00')
        full = generate(fields=1, full_band_burst=True)
        time = np.arange(len(full['truth_ire'])) / 40e6
        local = time - 50 * LINE_SAMPLES / 40e6
        window = (local > 5.8e-6) & (local < 7.3e-6)
        angle = 2*np.pi*(315e6/88)*time[window]
        design = np.column_stack((np.sin(angle), np.cos(angle), np.ones(window.sum())))
        fit = np.linalg.lstsq(design, full['truth_ire'][window], rcond=None)[0]
        self.assertAlmostEqual(np.hypot(fit[0], fit[1]), 20, places=4)

    def test_interpolator_dc_tones_and_alias_rejection(self):
        n = np.arange(16000)
        positions = 1000.123 + np.arange(3500) * (40000000 / (4 * 315e6 / 88))
        valid = np.ones(n.shape, dtype=bool)
        dc, good = interpolate(np.full(n.shape, 37.), valid, positions)
        self.assertTrue(good.all())
        np.testing.assert_allclose(dc, 37, atol=1e-12)
        for hz in (100000, 1000000, 3000000, 315e6/88, 4200000):
            x = 20 * np.sin(2 * np.pi * hz * n / 40e6)
            y, good = interpolate(x, valid, positions)
            expected = 20 * np.sin(2 * np.pi * hz * positions / 40e6)
            self.assertTrue(good.all())
            self.assertLess(np.max(abs(y - expected)), .003)
        for hz in (6800000, 7200000, 9000000, 12000000):
            y, _ = interpolate(np.sin(2*np.pi*hz*n/40e6), valid, positions)
            self.assertLess(np.max(abs(y)), .001)  # at least 60 dB peak suppression

    def test_kernel_support_never_bridges_bad_samples(self):
        x = np.full(1000, 10.)
        valid = np.ones(1000, dtype=bool)
        valid[500] = False
        x[500] = np.nan
        positions = np.array([-1, 0, 48, 450, 452, 500, 547, 548, 950, 999, 1001], dtype=float)
        y, good = interpolate(x, valid, positions)
        expected = np.array([False, False, True, True, False, False, False, True, True, False, False])
        np.testing.assert_array_equal(good, expected)
        self.assertTrue(np.isnan(y[~good]).all())
        np.testing.assert_allclose(y[good], 10)

    def test_fractional_edge_and_ambiguous_crossing(self):
        values = np.array([0, 0, -10, -30, -40, -40, -40, -40, -40, -40.])
        good = np.ones(len(values), dtype=bool)
        self.assertEqual(refine_edge(values, good, 3), 2.5)
        good[2] = False
        self.assertIsNone(refine_edge(values, good, 3))
        self.assertIsNone(refine_edge(np.array([0., -40, 0, -40, -40]), np.ones(5, dtype=bool), 3))

    def test_rf_to_tbc_timing_and_missing_boundaries(self):
        fixture = generate(fields=2, jitter_us=.65, rate_ppm=700, noise_rms=.015, missing_h=(60, 61), full_band_burst=True)
        fm = demodulate(fixture['rf'], system='NTSC', cutoff_hz=5200000)
        y, valid = apply(fm.ire, valid=fm.valid, system='NTSC')
        sync = recover(y, valid)
        out = correct(y, valid, sync)
        self.assertEqual(out.ire.shape, (2, 263, 910))
        self.assertEqual(out.fields[1]['continuity_from_previous'], 'observed_adjacent')
        for slot in (43, 44, 45):
            self.assertFalse(out.valid[0, slot].any())
            self.assertTrue(np.isnan(out.ire[0, slot]).all())
        self.assertTrue(out.row_good[0, 46])
        self.assertGreater(out.row_good.sum(), 490)
        for f in range(2):
            rows = np.flatnonzero(out.row_good[f])
            target = (16 + 262.5*f + .5*(f % 2) + rows[:, None] + np.arange(910)[None, :]/910) * LINE_SAMPLES
            oracle = np.interp(target, fixture['warp_nominal'], fixture['warp_actual'])
            error_ns = (out.source_position[f, rows] - oracle) * 25
            self.assertLess(np.max(abs(error_ns)), 40)
        # An interior sample gap invalidates all intersecting FIR supports,
        # while preserving other known pixels and the row's original slot.
        hole = int(out.source_position[0, 50, 450])
        valid[hole] = False
        damaged = correct(y, valid, sync)
        self.assertFalse(damaged.row_good[0, 50])
        self.assertEqual(damaged.reason[0, 50], 'invalid_support')
        self.assertGreater(damaged.valid[0, 50].sum(), 800)
        # Removing a field identity must never retain apparently valid pixels.
        sync['fields'][0]['parity_known'] = False
        unknown = correct(y, valid, sync)
        self.assertFalse(unknown.valid[0].any())
        self.assertTrue(np.all(unknown.reason[0] == 'unknown_field'))

    def test_missing_field_is_not_invented(self):
        fixture = generate(fields=3, missing_vertical=((1, 8),))
        values = fixture['truth_ire']
        valid = np.ones(len(values), dtype=bool)
        out = correct(values, valid, recover(values, valid))
        self.assertEqual(len(out.fields), 2)
        self.assertEqual([p['parity'] for p in out.fields], [0, 0])
        self.assertEqual(out.fields[1]['continuity_from_previous'], 'unconfirmed_gap')
        positions = out.source_position[out.valid]
        self.assertFalse(np.any((positions >= fixture['field_starts'][1]) &
                               (positions < fixture['field_starts'][2])))

    def test_absolute_index_provenance(self):
        values = np.zeros(60000)
        values[100:192] = -40
        edges = [100 + k*2542 for k in range(11, 21)]
        for edge in edges: values[edge:edge+188] = -40
        valid = np.ones(len(values), dtype=bool)
        def events(offset):
            return dict(fields=[dict(start=100+offset, parity=0, parity_known=True, confirmed_at=22000+offset)],
                        lines=[dict(start=edge+offset, locked=True, missed=0) for edge in edges])
        a = correct(values, valid, events(0))
        b = correct(values, valid, events(2**32), start_sample=2**32)
        np.testing.assert_array_equal(a.valid, b.valid)
        np.testing.assert_allclose(a.ire, b.ire, equal_nan=True)
        np.testing.assert_allclose(b.source_position[b.valid] - 2**32, a.source_position[a.valid], atol=1e-6)

    def test_invalid_input_and_empty_event_stream(self):
        empty = correct(np.zeros(100), np.ones(100, dtype=bool), dict(fields=[], lines=[]))
        self.assertEqual(empty.ire.shape, (0, 263, OUTPUT_SAMPLES))
        with self.assertRaises(ValueError): interpolate([0, np.nan], [True, True], [0.])
        with self.assertRaises(ValueError): interpolate([0], [True], [np.inf])
        with self.assertRaises(ValueError): correct([0], [], dict(fields=[], lines=[]))
        with self.assertRaises(ValueError): correct([0], [True], dict(fields=[], lines=[]), start_sample=2**40)


if __name__ == '__main__':
    unittest.main()
