import unittest
import numpy as np
from decoder.audio_tbc import Anchor, resample, LINE_TICKS


class AudioTBCTests(unittest.TestCase):
    def fixture(self, speed=1., rf_origin=0, tick_origin=0):
        # A 3 kHz recorded tone observed under a constant transport speed error.
        time = np.arange(6000)/48000
        pcm = np.repeat(np.sin(2*np.pi*3000*time/speed)[:, None], 2, axis=1)
        anchors = []
        for tick in range(0, 2700000, LINE_TICKS):
            source = tick*40/27*speed
            fixed = round(source*256)
            anchors.append(Anchor(tick_origin+tick, rf_origin+fixed//256, fixed%256))
        return pcm, np.ones_like(pcm, bool), anchors

    def test_rate_correction_and_no_extrapolation(self):
        for speed in [.985, 1., 1.015]:
            pcm, valid, anchors = self.fixture(speed)
            result = resample(pcm, valid, source_first_rf=0, anchors=anchors,
                              first_frame=0, frames=5200)
            good = result.valid[:, 0]
            expected = np.sin(2*np.pi*3000*np.arange(5200)/48000)
            self.assertGreater(good.sum(), 4600)
            self.assertLess(np.max(abs(result.pcm[good, 0]-expected[good])), .0002)
            self.assertFalse(result.valid[-200:].any())
            self.assertTrue((result.pcm[~result.valid] == 0).all())

    def test_high_counters_and_chunk_continuity(self):
        pcm, valid, anchors = self.fixture()
        base = resample(pcm, valid, source_first_rf=0, anchors=anchors,
                        first_frame=1000, frames=2000)
        # Tick origin must correspond to an integer PCM frame.
        tick_origin = (2**63//1125)*1125
        rf_origin = 2**63+123
        _, _, high = self.fixture(rf_origin=rf_origin, tick_origin=tick_origin)
        frame_origin = tick_origin*48000//27000000
        pieces = [resample(pcm, valid, source_first_rf=rf_origin, anchors=high,
                           first_frame=frame_origin+k, frames=1000)
                  for k in [1000, 2000]]
        np.testing.assert_array_equal(base.valid, np.concatenate([x.valid for x in pieces]))
        np.testing.assert_allclose(base.pcm, np.concatenate([x.pcm for x in pieces]),
                                   atol=1e-10)

    def test_varying_timebase_improves_tone(self):
        t = np.arange(6000)/48000
        def warp(time):
            return time + .005/(2*np.pi*80)*np.sin(2*np.pi*80*time)
        fine = np.arange(130001)/1_000_000
        original_time = np.interp(t, warp(fine), fine)
        pcm = np.repeat(np.sin(2*np.pi*3000*original_time)[:, None], 2, axis=1)
        anchors = []
        for tick in range(0, 2700000, LINE_TICKS):
            fixed = round(warp(tick/27000000)*40000000*256)
            anchors.append(Anchor(tick, fixed//256, fixed%256))
        result = resample(pcm, np.ones_like(pcm, bool), source_first_rf=0,
                          anchors=anchors, first_frame=0, frames=4800)
        good = result.valid[:, 0]
        truth = np.sin(2*np.pi*3000*t[:4800])
        corrected = np.sqrt(np.mean((result.pcm[good, 0]-truth[good])**2))
        original = np.sqrt(np.mean((pcm[:4800, 0][good]-truth[good])**2))
        self.assertLess(corrected, .001)
        self.assertGreater(original/corrected, 100)

    def test_gap_epoch_bad_anchor_and_speed_fail_closed(self):
        pcm, valid, anchors = self.fixture()
        restarted = [Anchor(a.tick, a.rf_index, a.phase, epoch=7) for a in anchors]
        resumed = resample(pcm, valid, source_first_rf=0, anchors=restarted,
                           first_frame=1000, frames=1000, epoch=7)
        self.assertTrue(resumed.valid.all())
        stale = resample(pcm, valid, source_first_rf=0, anchors=anchors,
                         first_frame=1000, frames=1000, epoch=7)
        self.assertFalse(stale.valid.any())
        for altered in [
            anchors[:200]+anchors[202:],
            anchors[:200]+[Anchor(a.tick, a.rf_index, a.phase, epoch=1)
                           for a in anchors[200:]],
            anchors[:200]+[Anchor(a.tick, a.rf_index, a.phase, good=False)
                           for a in anchors[200:]]]:
            result = resample(pcm, valid, source_first_rf=0, anchors=altered,
                              first_frame=0, frames=4000)
            self.assertFalse(result.valid[611:613].any())
        pcm, valid, anchors = self.fixture(1.03)
        result = resample(pcm, valid, source_first_rf=0, anchors=anchors,
                          first_frame=0, frames=4000)
        self.assertFalse(result.valid.any())

    def test_channel_invalid_support_and_bad_order(self):
        pcm, valid, anchors = self.fixture()
        valid[1000, 0] = False
        result = resample(pcm, valid, source_first_rf=0, anchors=anchors,
                          first_frame=990, frames=20)
        self.assertFalse(result.valid[:, 0].any())
        self.assertTrue(result.valid[:, 1].all())
        with self.assertRaises(ValueError):
            resample(pcm, valid, source_first_rf=0, anchors=anchors[::-1],
                     first_frame=0, frames=100)


if __name__ == '__main__':
    unittest.main()
