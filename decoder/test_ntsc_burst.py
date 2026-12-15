import unittest
import numpy as np
from decoder.ntsc_burst import Lock, measure, wrap, ANGLE, WINDOW, align
from decoder.ntsc_tbc import Corrected, LINE_SAMPLES


class BurstTests(unittest.TestCase):
    def test_measurement_and_quality_gates(self):
        for phase in (-3.13, -.4, 0., 3.13):
            fit = measure(7 + 20*np.sin(ANGLE+phase), np.ones(910, bool))
            self.assertTrue(fit['usable'])
            self.assertAlmostEqual(wrap(fit['phase']-phase), 0, places=12)
        self.assertFalse(measure(4*np.sin(ANGLE), np.ones(910, bool))['usable'])
        bad = np.ones(910, bool)
        bad[np.flatnonzero(WINDOW)[3]] = False
        self.assertIsNone(measure(np.sin(ANGLE), bad))
        noisy = 20*np.sin(ANGLE) + 15*np.sin(ANGLE*.37)
        self.assertFalse(measure(noisy, np.ones(910, bool))['usable'])

    def test_wrap_holdover_loss_and_phase_step(self):
        lock = Lock()
        for phase in (3.13, -3.13):
            self.assertEqual(lock.update(phase)[1], 'acquiring')
        self.assertEqual(lock.update(3.14)[1], 'measured')
        delta, state = lock.update(-3.12)
        self.assertEqual(state, 'measured')
        self.assertLess(abs(delta), .05)
        for _ in range(2):
            self.assertEqual(lock.update(None), (delta, 'holdover'))
        self.assertEqual(lock.update(None)[1], 'unlocked')
        for phase in (0., .01, -.01): lock.update(phase)
        self.assertEqual(lock.update(1.5)[1], 'acquiring')
        self.assertEqual(lock.update(1.51)[1], 'acquiring')
        self.assertEqual(lock.update(1.49)[1], 'measured')

    def test_raw_resampling_sign_alternation_provenance_and_gap(self):
        # Analytic carrier independent of RF fixtures; known coordinate errors.
        count = 12
        n = np.arange(int((count+3)*LINE_SAMPLES))
        values = 20*np.sin(2*np.pi*(315e6/88)*n/40e6 + .8)
        shifts = np.array([0, 0, 0, .2, -.3, .1, 0, 0, 0, .3, -.1, .2])
        left = (np.arange(count)+1)*LINE_SAMPLES + shifts
        source = left[:, None] + np.arange(910)*LINE_SAMPLES/910
        pixels = 20*np.sin(2*np.pi*(315e6/88)*source/40e6 + .8)
        mask = np.ones((1,count,910), bool)
        tbc = Corrected(pixels[None], mask, source[None]+2**32,
                        left[None]+2**32, left[None]+LINE_SAMPLES+2**32,
                        mask.all(axis=2), np.full((1,count), 'good'), [{}])
        result = align(values, np.ones(len(values), bool), tbc, start_sample=2**32)
        self.assertTrue(np.all(result.status[0,2:] == 'measured'))
        # Corrected positions return to the independently known ideal grid.
        expected = (np.arange(count)+1)[:,None]*LINE_SAMPLES + np.arange(910)*LINE_SAMPLES/910
        self.assertLess(np.max(abs(result.source_position[0,2:]-2**32-expected[2:])), 1e-6)
        phases = [wrap(measure(result.ire[0,r], result.valid[0,r])['phase']-r*np.pi)
                  for r in range(2,count)]
        self.assertLess(np.std(phases), 1e-4)
        # A weak burst, two absent bursts, then a coherent phase step.
        tbc.ire[0,3] *= .2
        tbc.ire[0,4:6] = 0
        tbc.ire[0,6:] = 20*np.sin(2*np.pi*(315e6/88)*source[6:]/40e6 + .8 + 1.5)
        faulted = align(values, np.ones(len(values), bool), tbc, start_sample=2**32)
        self.assertEqual(faulted.status[0,3:9].tolist(),
                         ['holdover', 'holdover', 'unlocked', 'acquiring', 'acquiring', 'measured'])
        np.testing.assert_array_equal(faulted.ire[0,5], tbc.ire[0,5])
        tbc.ire[0] = pixels
        tbc.row_good[0,5] = False
        tbc.valid[0,5] = False
        result = align(values, np.ones(len(values), bool), tbc, start_sample=2**32)
        self.assertEqual(result.status[0,5], 'invalid_row')
        self.assertFalse(result.valid[0,5].any())
        self.assertEqual(result.status[0,6], 'acquiring')
        raw_valid = np.ones(len(values), bool)
        raw_valid[int(source[10,400])] = False
        result = align(values, raw_valid, tbc, start_sample=2**32)
        self.assertEqual(result.status[0,10], 'invalid_support')
        self.assertFalse(result.valid[0,10,400])


if __name__ == '__main__':
    unittest.main()
