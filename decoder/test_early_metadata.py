import unittest
from decoder.ntsc_metadata import Metadata


class EarlyMetadataTests(unittest.TestCase):
    def test_slope_fallback_breaks_both_pairs(self):
        m=Metadata(); m.field(0,0,True)
        self.assertFalse(m.line(10*2542).pair)
        self.assertFalse(m.line(11*2542,slope=False).pair)
        self.assertFalse(m.line(12*2542).pair)
        self.assertTrue(m.line(13*2542).pair)

    def test_cancel_preserves_mapping_but_breaks_pair(self):
        m=Metadata(); m.field(0,0,True)
        for k in range(10,30): m.line(k*2542)
        m.cancel(); d=m.line(30*2542)
        self.assertTrue(d.known); self.assertEqual(d.slot,30); self.assertFalse(d.pair)
        self.assertTrue(m.line(31*2542).pair)
