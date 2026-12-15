import unittest
import numpy as np
from decoder.ntsc_fields import generate, H
from decoder.ntsc_sync import recover, Tracker, Pulse
from decoder.video_fm import demodulate
from decoder.video_deemphasis import apply


class NtscSyncTests(unittest.TestCase):
    def test_independent_field_geometry(self):
        f = generate(fields=2)
        np.testing.assert_allclose(np.diff(f['field_starts']), 40e6 * 1001 / 60000, atol=1e-8)
        pulses = f['pulses']
        for start in f['field_starts']:
            vertical = [p for p in pulses if start <= p[1] < start + 9 * H - .01]
            self.assertEqual([p[0] for p in vertical], [2]*6 + [3]*6 + [2]*6)
            np.testing.assert_allclose(np.diff([p[1] for p in vertical]), 40e6 * 1001 / 31500000, atol=1e-8)
        self.assertAlmostEqual((f['field_starts'][1] / H) % 1, .5)

    def test_complete_rf_chain_and_disturbances(self):
        for disturbed in (False, True):
            f = generate(jitter_us=.65 if disturbed else 0, rate_ppm=700 if disturbed else 0,
                         noise_rms=.015 if disturbed else 0,
                         missing_h=(60, 61) if disturbed else (),
                         missing_vertical=((1, 8),) if disturbed else ())
            fm = demodulate(f['rf'], system='NTSC', cutoff_hz=5200000)
            y, valid = apply(fm.ire, valid=fm.valid, system='NTSC')
            result = recover(y, valid)
            expected = [0, 2] if disturbed else [0, 1, 2]
            self.assertEqual(len(result['fields']), len(expected))
            for found, field in zip(result['fields'], expected):
                self.assertTrue(found['parity_known'])
                self.assertEqual(found['parity'], field % 2)
                self.assertLess(abs(found['start'] - f['field_starts'][field]), 4)
            self.assertEqual(sum(p['missed'] for p in result['lines']), 2 if disturbed else 0)
            expected_h = np.array([p[1] for p in f['pulses'] if p[0] == 1 and not p[3]])
            errors = [np.min(abs(expected_h - p['start'])) for p in result['lines']]
            self.assertLess(max(errors), 4)
            self.assertGreater(sum(p['locked'] for p in result['lines']), 750)

    def test_width_qualification_and_partial_pulses(self):
        x = np.zeros(16000)
        x[:188] = -40  # unknown leading edge at block start must be discarded
        widths = [20, 92, 188, 1084, 400, 2000]
        cursor = 500
        for width in widths:
            x[cursor:cursor+width] = -40
            cursor += width + 500
        r = recover(x, start_sample=2**32)
        self.assertEqual([p.kind for p in r['pulses']], [2, 1, 3])
        self.assertGreater(r['pulses'][0].start, 2**32)
        self.assertEqual(r['fields'], [])

    def test_invalid_gap_discards_crossing_pulse(self):
        x = np.zeros(1000)
        x[100:288] = -40
        x[600:788] = -40
        valid = np.ones(1000, dtype=bool)
        valid[180:220] = False
        r = recover(x, valid)
        self.assertEqual([p.start for p in r['pulses']], [600])

    def test_broken_sequence_and_unknown_parity(self):
        tracker = Tracker()
        found = []
        for i, kind in enumerate([2]*6 + [3]*6 + [2]*6):
            field, _ = tracker.step(Pulse(kind, i*1271, i*1271+92))
            if field: found.append(field)
        self.assertEqual(found, [(0, 0, False)])
        tracker.reset()
        for i, kind in enumerate([2]*6 + [3]*5 + [2]*6):
            self.assertIsNone(tracker.step(Pulse(kind, i*1271, i*1271+92))[0])

    def test_parameter_rejection(self):
        for kwargs in ({'fields': 0}, {'jitter_us': -1}, {'rate_ppm': 3000}):
            with self.assertRaises(ValueError): generate(**kwargs)
        with self.assertRaises(ValueError): recover([0, np.nan], [True, True])
        with self.assertRaises(ValueError): recover([0], [True, False])


if __name__ == '__main__':
    unittest.main()
