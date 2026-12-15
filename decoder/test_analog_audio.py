import unittest
import numpy as np
from decoder.analog_audio import CARRIERS, decode_block


class AnalogAudioTests(unittest.TestCase):
    def test_two_carriers_with_video_interference(self):
        fs = 40_000_000
        t = np.arange(2_400_000)/fs
        # Independently integrated sinusoidal FM, unequal channels + video.
        rf = 511.5 + 180*np.cos(2*np.pi*8.1e6*t)
        for carrier, tone, amplitude in zip(CARRIERS, [1000, 3000], [50, 35]):
            rf += amplitude*np.cos(2*np.pi*carrier*t -
                                   25000/tone*np.cos(2*np.pi*tone*t))
        pcm, valid, _ = decode_block(np.rint(rf).astype(np.uint16))
        time = np.arange(len(pcm))/48000 + 0.5/400000
        window = slice(480, -480)
        self.assertTrue(valid[window].all())
        for channel, tone, other in [(0, 1000, 3000), (1, 3000, 1000)]:
            def amplitude(f):
                return abs(2*np.mean(pcm[window, channel] *
                                     np.exp(-2j*np.pi*f*time[window])))
            expected = 25000*abs((1+2j*np.pi*tone*5.3e-6) /
                                 (1+2j*np.pi*tone*75e-6))
            self.assertLess(abs(amplitude(tone)/expected-1), 0.015)
            self.assertLess(amplitude(other)/amplitude(tone), 0.005)

    def test_absent_carriers_muted(self):
        pcm, valid, _ = decode_block(np.full(800000, 512))
        self.assertFalse(valid.any())
        self.assertTrue((pcm == 0).all())

    def test_input_validation(self):
        with self.assertRaises(ValueError):
            decode_block(np.full(400000, 1024))

    def test_overlap_matches_continuous_and_dropout_is_flagged(self):
        t = np.arange(4_400_000)/40_000_000
        rf = 511.5 + 60*np.cos(2*np.pi*CARRIERS[0]*t -
                               20*np.cos(2*np.pi*1000*t))
        codes = np.rint(rf).astype(np.uint16)
        whole, whole_valid, _ = decode_block(codes)
        pieces = []
        for start in [0, 2_000_000]:
            part, valid, _ = decode_block(codes[start:start+2_400_000])
            self.assertTrue(valid[240:2640, 0].all())
            pieces.append(part[240:2640, 0])
        joined = np.concatenate(pieces)
        self.assertLess(np.max(np.abs(joined-whole[240:5040, 0])), 0.01)
        codes[1_600_000:2_400_000] = 512
        audio, valid, _ = decode_block(codes)
        self.assertFalse(valid[2200:2600, 0].any())
        self.assertTrue((audio[2200:2600, 0] == 0).all())


if __name__ == '__main__':
    unittest.main()
