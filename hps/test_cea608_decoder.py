"""Unit tests for NTSC Line 21 CEA-608 closed caption decoder."""
import unittest

from cea608_decoder import (
    AMBER,
    CYAN,
    GREEN,
    WHITE,
    Cea608Decoder,
    parse_video_cc_sysfs,
)


def _odd(b7: int) -> int:
    p = bin(b7 & 0x7F).count("1") & 1
    return (b7 & 0x7F) | (0x00 if p else 0x80)


class TestCea608Decoder(unittest.TestCase):
    def test_parse_video_cc_sysfs(self):
        self.assertEqual(parse_video_cc_sysfs("0\n"), (False, []))
        self.assertEqual(parse_video_cc_sysfs("1\n"), (True, []))
        parsed = parse_video_cc_sysfs("1 02094 16948\n")
        self.assertEqual(parsed, (True, [(0, 0x94, 0x20), (1, 0x48, 0x69)]))
        self.assertIsNone(parse_video_cc_sysfs("bad"))

    def test_pop_on_caption_and_duplicate_ctrl_suppression(self):
        dec = Cea608Decoder("cc1")
        # RCL sent twice (standard CEA-608 redundancy)
        dec.feed_pair(0, _odd(0x14), _odd(0x20), now=1.0)
        dec.feed_pair(0, _odd(0x14), _odd(0x20), now=1.02)
        # PAC row 15, col 4, white (0x14, 0x72 -> row 15, indent 4)
        dec.feed_pair(0, _odd(0x14), _odd(0x72), now=1.04)
        # "HELLO!"
        dec.feed_pair(0, _odd(ord("H")), _odd(ord("E")), now=1.06)
        dec.feed_pair(0, _odd(ord("L")), _odd(ord("L")), now=1.08)
        dec.feed_pair(0, _odd(ord("O")), _odd(ord("!")), now=1.10)
        # Still hidden in non-displayed memory before EOC!
        self.assertEqual(dec.displayed_lines(), [])
        # EOC flips buffers
        dec.feed_pair(0, _odd(0x14), _odd(0x2F), now=1.12)
        self.assertEqual(dec.displayed_lines(), ["HELLO!"])

        # Subsequent pop-on caption without EDM/ENM must NOT bleed previous text
        dec.feed_pair(0, _odd(0x14), _odd(0x20), now=1.50)
        dec.feed_pair(0, _odd(0x14), _odd(0x72), now=1.52)
        dec.feed_pair(0, _odd(ord("O")), _odd(ord("K")), now=1.54)
        dec.feed_pair(0, _odd(0x14), _odd(0x2F), now=1.56)
        self.assertEqual(dec.displayed_lines(), ["OK"])

        # Re-send HELLO! for the OSD payload check below
        dec.feed_pair(0, _odd(0x14), _odd(0x20), now=1.60)
        dec.feed_pair(0, _odd(0x14), _odd(0x72), now=1.62)
        for a, b in (("H", "E"), ("L", "L"), ("O", "!")):
            dec.feed_pair(0, _odd(ord(a)), _odd(ord(b)), now=1.64)
        dec.feed_pair(0, _odd(0x14), _odd(0x2F), now=1.66)

        # Verify bottom-aligned 4-row OSD payload with 1-char pill padding
        payload = dec.render_osd_payload()
        rows = payload.rstrip("\n").split("\n")
        self.assertEqual(len(rows), 4)
        self.assertEqual(rows[:3], ["", "", ""])
        # Row 3 (bottom) has 32 cells = 64 chars; col 3..10 have bg_en=1 ('4')
        self.assertEqual(len(rows[3]), 64)
        self.assertEqual(rows[3][0:6], "0 0 0 ")
        self.assertEqual(rows[3][6:22], "4 4H4E4L4L4O4!4 ")
        self.assertEqual(rows[3][22:26], "0 0 ")

    def test_roll_up_captions_and_cr(self):
        dec = Cea608Decoder("cc1")
        # RU2 + PAC row 15
        dec.feed_pair(0, _odd(0x14), _odd(0x25), now=2.0)
        dec.feed_pair(0, _odd(0x14), _odd(0x70), now=2.02)
        dec.feed_pair(0, _odd(ord("O")), _odd(ord("N")), now=2.04)
        dec.feed_pair(0, _odd(ord("E")), _odd(0x00), now=2.06)
        self.assertEqual(dec.displayed_lines(), ["ONE"])
        # CR rolls "ONE" up to row 14 and starts "TWO" on row 15
        dec.feed_pair(0, _odd(0x14), _odd(0x2D), now=2.08)
        dec.feed_pair(0, _odd(ord("T")), _odd(ord("W")), now=2.10)
        dec.feed_pair(0, _odd(ord("O")), _odd(0x00), now=2.12)
        self.assertEqual(dec.displayed_lines(), ["ONE", "TWO"])
        # Another CR scrolls "ONE" out of the 2-row window
        dec.feed_pair(0, _odd(0x14), _odd(0x2D), now=2.14)
        dec.feed_pair(0, _odd(ord("3")), _odd(0x00), now=2.16)
        self.assertEqual(dec.displayed_lines(), ["TWO", "3"])

    def test_channel_filtering_cc1_vs_cc2_vs_cc3(self):
        dec_cc2 = Cea608Decoder("cc2")
        # CC1 pair on field 1 must be ignored by CC2
        dec_cc2.feed_pair(0, _odd(0x14), _odd(0x29), now=1.0)
        dec_cc2.feed_pair(0, _odd(ord("A")), _odd(ord("B")), now=1.02)
        self.assertEqual(dec_cc2.displayed_lines(), [])
        # CC2 pair (0x1C RDC) on field 1 is accepted
        dec_cc2.feed_pair(0, _odd(0x1C), _odd(0x29), now=1.04)
        dec_cc2.feed_pair(0, _odd(ord("O")), _odd(ord("K")), now=1.06)
        self.assertEqual(dec_cc2.displayed_lines(), ["OK"])

        # CC3 listens only to field 2 (parity=1)
        dec_cc3 = Cea608Decoder("cc3")
        dec_cc3.feed_pair(0, _odd(0x14), _odd(0x29), now=1.0)
        dec_cc3.feed_pair(0, _odd(ord("X")), _odd(ord("Y")), now=1.02)
        self.assertEqual(dec_cc3.displayed_lines(), [])
        dec_cc3.feed_pair(1, _odd(0x15), _odd(0x29), now=1.04)
        dec_cc3.feed_pair(1, _odd(ord("F")), _odd(ord("2")), now=1.06)
        self.assertEqual(dec_cc3.displayed_lines(), ["F2"])

    def test_colors_special_chars_and_stale_timeout(self):
        dec = Cea608Decoder("cc1", stale_timeout_s=5.0)
        dec.feed_pair(0, _odd(0x14), _odd(0x29), now=10.0)  # RDC paint-on
        dec.feed_pair(0, _odd(0x14), _odd(0x62), now=10.02)  # PAC row 15, green (color=1)
        dec.feed_pair(0, _odd(0x11), _odd(0x37), now=10.04)  # musical note -> '*'
        dec.feed_pair(0, _odd(ord("H")), _odd(ord("i")), now=10.06)
        self.assertEqual(dec.displayed_lines(), ["*Hi"])
        self.assertEqual(dec.displayed[14][0], (GREEN, "*"))
        # Stale timeout clears displayed captions cleanly
        self.assertFalse(dec.tick(True, now=14.0))
        self.assertTrue(dec.tick(False, now=16.0))
        self.assertEqual(dec.displayed_lines(), [])

    def test_rollup_repeated_ru_shrink_and_cc2_does_not_defeat_stale(self):
        dec = Cea608Decoder("cc1", stale_timeout_s=5.0)
        # Enter RU4 and write 4 lines
        dec.feed_pair(0, _odd(0x14), _odd(0x27), now=1.00)  # RU4
        for idx, txt in enumerate(("L1", "L2", "L3", "L4")):
            if idx > 0:
                dec.feed_pair(0, _odd(0x14), _odd(0x2D), now=1.00 + idx * 0.1)  # CR
            dec.feed_pair(0, _odd(ord(txt[0])), _odd(ord(txt[1])), now=1.02 + idx * 0.1)
        # Repeated RU4 mid-line must NOT reset cursor to col 0
        dec.feed_pair(0, _odd(0x14), _odd(0x27), now=1.50)
        dec.feed_pair(0, _odd(ord("X")), _odd(0x00), now=1.52)
        self.assertEqual(dec.displayed_lines(), ["L1", "L2", "L3", "L4X"])
        # Shrinking RU4 -> RU2 must clear the top 2 stale rows above the 2-row window
        dec.feed_pair(0, _odd(0x14), _odd(0x25), now=1.60)  # RU2
        self.assertEqual(dec.displayed_lines(), ["L3", "L4X"])
        # Activity on unselected CC2 or Text mode must NOT refresh CC1 stale timer
        dec.feed_pair(0, _odd(0x1C), _odd(0x29), now=5.50)  # CC2 RDC
        dec.feed_pair(0, _odd(ord("Z")), _odd(ord("Z")), now=5.60)
        dec.feed_pair(0, _odd(0x14), _odd(0x2A), now=6.00)  # CC1 TR (Text mode)
        dec.feed_pair(0, _odd(ord("T")), _odd(ord("X")), now=6.10)
        self.assertTrue(dec.tick(True, now=7.00))
        self.assertEqual(dec.displayed_lines(), [])


if __name__ == "__main__":
    unittest.main()
