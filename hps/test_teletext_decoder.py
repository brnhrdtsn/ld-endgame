"""Unit tests for ETS 300 706 World System Teletext (WST) subtitle decoder."""
import unittest

from hps.teletext_decoder import (
    AMBER,
    CYAN,
    GREEN,
    TTX_COLS,
    TTX_MODES,
    TTX_ROWS,
    WHITE,
    TeletextDecoder,
    build_header_packet,
    build_row_packet,
    ham84_decode,
    ham84_encode,
    odd_parity_encode,
    packet_to_sysfs_words,
)


class TeletextDecoderTests(unittest.TestCase):
    def test_hamming84_roundtrip_1bit_correct_2bit_reject(self):
        for n in range(16):
            enc = ham84_encode(n)
            self.assertEqual(ham84_decode(enc), n)
            # Every single-bit flip must correct back to n
            for b in range(8):
                self.assertEqual(ham84_decode(enc ^ (1 << b)), n, f"n={n}, bit={b}")
            # Every two-bit flip must be rejected (-1)
            for b1 in range(8):
                for b2 in range(b1 + 1, 8):
                    self.assertEqual(ham84_decode(enc ^ (1 << b1) ^ (1 << b2)), -1, f"n={n}, b1={b1}, b2={b2}")

    def test_page_888_boxed_subtitles_and_erase(self):
        dec = TeletextDecoder(mode="888", stale_timeout_s=10.0)
        hdr = build_header_packet(888, erase=True, subtitle=True)
        row20 = build_row_packet(8, 20, "Hello World!", boxed=True, color=7, double_height=True)
        row22 = build_row_packet(8, 22, "Page 888 Live", boxed=True, color=3)  # yellow -> AMBER

        for pkt in (hdr, row20, row22):
            for flag, b1, b2 in packet_to_sysfs_words(pkt):
                dec.feed_word(flag, b1, b2, now=1.0)

        self.assertTrue(dec.present)
        self.assertEqual(dec.active_page, 888)
        self.assertIn(888, dec.subtitle_pages)
        self.assertEqual(dec.packets_decoded, 3)
        self.assertEqual(dec.displayed_lines(), ["Hello World!", "Page 888 Live"])

        payload = dec.render_osd_payload()
        lines = payload.splitlines()
        self.assertEqual(len(lines), TTX_ROWS)
        # Top 2 rows blank (bottom-aligned), bottom 2 rows 32 cells = 64 ASCII chars
        self.assertEqual(lines[0], "")
        self.assertEqual(lines[1], "")
        self.assertEqual(len(lines[2]), TTX_COLS * 2)
        self.assertEqual(len(lines[3]), TTX_COLS * 2)
        # Row 20 white (bg=4 + 0 = '4'), Row 22 yellow -> AMBER (bg=4 + 2 = '6')
        self.assertIn("4H4e4l4l4o", lines[2])
        self.assertIn("6P6a6g6e", lines[3])

        # Erase page (C4=1) clears subtitle cleanly
        hdr_clear = build_header_packet(888, erase=True, subtitle=True)
        changed = False
        for flag, b1, b2 in packet_to_sysfs_words(hdr_clear):
            if dec.feed_word(flag, b1, b2, now=2.0):
                changed = True
        self.assertTrue(changed)
        self.assertEqual(dec.displayed_lines(), [])

    def test_auto_mode_discovers_subtitle_page_and_ignores_non_subtitle(self):
        dec = TeletextDecoder(mode="auto")
        # Magazine 1 index page 100 (NOT subtitle, C6=0)
        for pkt in (
            build_header_packet(100, erase=True, subtitle=False),
            build_row_packet(1, 5, "BBC CEEFAX INDEX", boxed=False),
        ):
            for w in packet_to_sysfs_words(pkt):
                dec.feed_word(*w, now=1.0)
        self.assertEqual(dec.displayed_lines(), [])
        self.assertEqual(dec.subtitle_pages, set())

        # Now Page 777 arrives with C6=1 (Subtitle flag set)
        for pkt in (
            build_header_packet(777, erase=True, subtitle=True),
            build_row_packet(7, 22, "Auto locked 777", boxed=True, color=2),  # green
        ):
            for w in packet_to_sysfs_words(pkt):
                dec.feed_word(*w, now=1.5)
        self.assertEqual(dec.active_page, 777)
        self.assertEqual(dec.displayed_lines(), ["Auto locked 777"])
        self.assertIn("5A5u5t5o", dec.render_osd_payload())  # GREEN = 1 -> bg+1 = '5'

        # Once Page 888 also appears with C6=1, auto prefers 888
        for pkt in (
            build_header_packet(888, erase=True, subtitle=True),
            build_row_packet(8, 22, "Preferred 888", boxed=True, color=6),  # cyan
        ):
            for w in packet_to_sysfs_words(pkt):
                dec.feed_word(*w, now=2.0)
        self.assertEqual(dec.active_page, 888)
        self.assertEqual(dec.displayed_lines(), ["Preferred 888"])
        self.assertIn("7P7r7e7f", dec.render_osd_payload())  # CYAN = 3 -> bg+3 = '7'

    def test_parallel_and_serial_magazine_interleaving(self):
        dec = TeletextDecoder(mode="888")
        # Parallel mode (C11=0): Mag 8 starts Page 888, Mag 1 sends Page 100 in between, Mag 8 row 20 still belongs to 888!
        for pkt in (
            build_header_packet(888, erase=True, subtitle=True, serial=False),
            build_header_packet(100, erase=True, subtitle=False, serial=False),
            build_row_packet(1, 20, "WRONG MAG 100", boxed=True),
            build_row_packet(8, 20, "RIGHT MAG 888", boxed=True),
        ):
            for w in packet_to_sysfs_words(pkt):
                dec.feed_word(*w, now=1.0)
        self.assertEqual(dec.displayed_lines(), ["RIGHT MAG 888"])

        # Serial mode (C11=1): Mag 1 header terminates Mag 8 Page 888 reception
        for pkt in (
            build_header_packet(888, erase=True, subtitle=True, serial=True),
            build_header_packet(100, erase=True, subtitle=False, serial=True),
            build_row_packet(8, 20, "SHOULD BE IGNORED", boxed=True),
        ):
            for w in packet_to_sysfs_words(pkt):
                dec.feed_word(*w, now=2.0)
        self.assertEqual(dec.displayed_lines(), [])

    def test_resync_truncation_wrapping_national_and_stale_timeout(self):
        dec = TeletextDecoder(mode="888", stale_timeout_s=5.0)
        # Feed truncated packet (only 5 words), then valid Page 888 with German national chars (C12..14 = 1)
        trunc = packet_to_sysfs_words(build_header_packet(888, erase=True, subtitle=True))[:5]
        for w in trunc:
            dec.feed_word(*w, now=1.0)
        self.assertEqual(dec.packets_decoded, 0)

        # Valid German subtitle (>32 chars to test word-wrap) with 0x7B ('ä' -> 'a') and 0x7E ('ß' -> 's')
        hdr = build_header_packet(888, erase=True, subtitle=True, national=1)
        raw = [0x0B, 0x0B] + [ord(c) for c in "Die Gro"] + [0x7E] + [ord(c) for c in "e W"] + [0x7B] + [ord(c) for c in "rme in Berlin heute Abend"] + [0x0A, 0x0A]
        row20 = build_row_packet(8, 20, raw_codes=raw)
        for pkt in (hdr, row20):
            for w in packet_to_sysfs_words(pkt):
                dec.feed_word(*w, now=1.0)

        lines = dec.displayed_lines()
        self.assertEqual(len(lines), 2)
        self.assertTrue(all(len(line) <= TTX_COLS for line in lines))
        joined = " ".join(lines)
        self.assertIn("Grose Warme", joined)
        self.assertIn("Abend", joined)

        # Parity error on re-transmission preserves previous good text instead of blanking
        bad_row = bytearray(row20)
        bad_row[10] ^= 0x80  # flip parity bit on one byte
        for w in packet_to_sysfs_words(bytes(bad_row)):
            dec.feed_word(*w, now=2.0)
        self.assertIn("Grose Warme", " ".join(dec.displayed_lines()))

        # Stale timeout clears subtitle cleanly
        self.assertFalse(dec.tick(True, now=4.0))
        self.assertTrue(dec.tick(False, now=8.0))
        self.assertEqual(dec.displayed_lines(), [])


if __name__ == "__main__":
    unittest.main()
