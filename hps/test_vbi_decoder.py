import unittest
from hps.vbi_decoder import decode_vbi_frame, parse_vbi_sysfs


class VbiDecoderTests(unittest.TestCase):
    def test_real_clv_laserdisc_vbi_vectors(self):
        # Real 2-field VBI captured from LightYearsAhead / text-vbi.json
        line = "0002 3f 8ae322 f0dd00 f0dd00 8dc000 87ffff 801ddd\n"
        d = parse_vbi_sysfs(line)
        self.assertIsNotNone(d)
        self.assertTrue(d["present"])
        self.assertEqual(d["seq"], 2)
        self.assertEqual(d["disc_type"], "CLV")
        self.assertEqual(d["timecode"], "00:00:03.22")
        self.assertEqual(d["chapter"], 1)
        self.assertTrue(d["cx"])
        self.assertEqual(d["size_in"], 12)
        self.assertEqual(d["side"], 1)
        self.assertEqual(d["sound_mode"], "Stereo")
        self.assertIn("00:00:03.22", d["summary"])
        self.assertIn("Ch 01", d["summary"])
        self.assertIn("CX On", d["summary"])

    def test_cav_frame_cx_off_side2_8inch(self):
        # Field 0: CAV frame 12345 + ch 07; Field 1: 0x8BAC12 (CX off, 8", Side 2, Mono, parity ok)
        # x3=0xC (8"=1, Side2=1), x4=0x1 (Mono), x5=0xE (x51=1,x52=1,x53=1 -> even parity with x44=1)
        d = decode_vbi_frame([0, 0xF12345, 0x807DDD, 0x8BAC1E, 0, 0], valid_mask=0b001110, seq=9)
        self.assertEqual(d["disc_type"], "CAV")
        self.assertEqual(d["cav_frame"], 12345)
        self.assertEqual(d["chapter"], 7)
        self.assertFalse(d["cx"])
        self.assertEqual(d["size_in"], 8)
        self.assertEqual(d["side"], 2)
        self.assertEqual(d["sound_mode"], "Mono")
        self.assertIn("Frame 12345", d["summary"])
        self.assertIn("CX Off", d["summary"])

    def test_blank_and_invalid_sysfs(self):
        d = parse_vbi_sysfs("0000 00 000000 000000 000000 000000 000000 000000\n")
        self.assertFalse(d["present"])
        self.assertEqual(d["summary"], "No VBI detected")
        self.assertIsNone(parse_vbi_sysfs("bad"))


if __name__ == "__main__":
    unittest.main()
