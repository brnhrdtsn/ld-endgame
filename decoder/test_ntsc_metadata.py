import unittest
from decoder.ntsc_metadata import Metadata


class MetadataTests(unittest.TestCase):
    def test_adjacency_gaps_and_origins(self):
        m=Metadata(); m.field(0,0,True)
        self.assertFalse(m.line(10*2542,restart=True).pair)
        self.assertTrue(m.line(11*2542).pair)
        x=m.line(14*2542,gap=True); self.assertEqual(x.slot,14); self.assertFalse(x.pair)
        self.assertFalse(m.line(15*2542,state=3).pair)
        self.assertFalse(m.line(16*2542).pair)
        self.assertFalse(m.line(17*2542,restart=True).pair)
        self.assertTrue(m.line(18*2542).pair)
        self.assertFalse(m.line(19*2542,good=False).pair)
        self.assertFalse(m.line(20*2542).pair)
        self.assertTrue(m.line(21*2542).pair)

    def test_late_confirmation_and_half_line_parity(self):
        m=Metadata(); self.assertFalse(m.line(8*2542).known)
        m.field(0,0,True); self.assertTrue(m.line(10*2542).known)
        base=1<<33; m.field(base,1,True)
        a=m.line(base+1271+10*2542); self.assertTrue(a.known); self.assertEqual(a.slot,10)
        self.assertFalse(a.pair); self.assertTrue(m.line(base+1271+11*2542).pair)

    def test_expiry_missing_field_and_sticky_loss(self):
        m=Metadata(); m.field(100,0,True)
        self.assertTrue(m.line(100+10*2542).known)
        self.assertFalse(m.line(100+20*2542).known)
        self.assertFalse(m.line(100+21*2542).known)
        m.field(1000000,0,True)
        self.assertTrue(m.line(1000000+10*2542).known)
        for slot in range(11,262): self.assertTrue(m.line(1000000+slot*2542).known)
        self.assertFalse(m.line(1000000+262*2542).known)
        self.assertFalse(m.line(1000000+263*2542).known)

    def test_unknown_parity_and_late_initial_anchor(self):
        m=Metadata(); m.field(0,0,False)
        self.assertFalse(m.line(10*2542).known)
        m=Metadata(); m.field(0,0,True)
        self.assertFalse(m.line(20*2542).known)
        self.assertFalse(m.line(21*2542).known)
        m=Metadata(); m.field(0,0,True)
        self.assertFalse(m.line(10*2542+800).known)
