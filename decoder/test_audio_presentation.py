import unittest
import numpy as np
from decoder.audio_presentation import Presentation
from decoder.audio_tbc import Anchor, FieldStart, LINE_TICKS, resample
from decoder import test_audio_tbc as fixtures


class VerticalTimingTests(unittest.TestCase):
    def test_only_qualified_bracketed_vbi_is_recovered(self):
        pcm, valid, anchors = fixtures.AudioTBCTests().fixture()
        # 12H gap, first equalizing edge one line after the left bracket.
        sparse = anchors[:201]+anchors[212:]
        field = FieldStart(anchors[201].rf_index, 0)
        kwargs = dict(source_first_rf=0, anchors=sparse, first_frame=500, frames=300)
        strict = resample(pcm, valid, **kwargs)
        fixed = resample(pcm, valid, fields=[field], **kwargs)
        recovered = fixed.valid[:, 0] & ~strict.valid[:, 0]
        self.assertGreater(recovered.sum(), 30)
        self.assertTrue(fixed.estimated_timing[recovered].all())
        np.testing.assert_array_equal(strict.pcm[strict.valid], fixed.pcm[strict.valid])
        for wrong in [FieldStart(field.rf_index, 0, good=False),
                      FieldStart(field.rf_index, 0, epoch=1),
                      FieldStart(field.rf_index+50000, 0)]:
            rejected = resample(pcm, valid, fields=[wrong], **kwargs)
            np.testing.assert_array_equal(rejected.valid, strict.valid)
        # Longer unsupported interval remains invalid despite a real field marker.
        kwargs['anchors'] = anchors[:201]+anchors[215:]
        self.assertFalse(resample(pcm, valid, fields=[field], **kwargs)
                         .estimated_timing.any())


class PresentationTests(unittest.TestCase):
    def test_video_repeat_drop_never_replays_audio(self):
        p = Presentation(100)
        data = np.repeat(np.arange(80)[:, None], 2, axis=1)
        self.assertTrue(p.push(0, 0, data, np.ones_like(data, bool)))
        self.assertEqual(p.present_video(0, 0, 0), 0)
        a, _ = p.play(20)
        self.assertEqual(p.present_video(0, 0, 0), 20)
        b, _ = p.play(20)
        self.assertEqual(p.present_video(0, 2, 40), 0)
        np.testing.assert_array_equal(np.concatenate([a, b]), data[:40])
        self.assertEqual((p.repeats, p.dropped_fields), (1, 1))

    def test_overflow_underrun_restart_and_stale(self):
        p = Presentation(8)
        data = np.ones((8, 2))
        good = np.ones_like(data, bool)
        self.assertTrue(p.push(0, 0, data, good))
        self.assertFalse(p.push(0, 8, data, good))
        self.assertEqual(len(p.queue), 8)
        p.play(8)
        out, valid = p.play(2)
        self.assertTrue((out == 0).all())
        self.assertFalse(valid.any())
        self.assertEqual(p.underruns, 2)
        p.restart(1, 100)
        self.assertFalse(p.push(0, 100, data, good))
        self.assertTrue(p.push(1, 100, data*2, good))
        out, valid = p.play(8)
        self.assertTrue((out == 2).all() and valid.all())
        with self.assertRaises(ValueError):
            p.present_video(0, 1, 100)

    def test_clock_rate_mismatch_is_visible_and_bounded(self):
        # Faster audio consumption drains FIFO; model does not hide drift.
        p = Presentation(960)
        data = np.ones((480, 2))
        valid = np.ones_like(data, bool)
        p.push(0, 0, data, valid)
        for n in range(100):
            p.push(0, (n+1)*480, data, valid)
            p.play(481)
        self.assertEqual(len(p.queue), 380)
        self.assertEqual(p.underruns, 0)
        self.assertEqual(p.cursor-48000, 100)


if __name__ == '__main__':
    unittest.main()
