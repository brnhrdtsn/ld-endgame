import unittest
import numpy as np
from decoder.fm_repair_experiment import repair_intervals,demodulate
from decoder.rf_conditioning import condition
from decoder.video_fm import synthesize

class RepairTests(unittest.TestCase):
    def test_candidate_bound_preserves_clean_and_rejects_long_loss(self):
        t=np.arange(8192)
        clean=synthesize(40+20*np.sin(2*np.pi*3579545*t/40000000),system='NTSC')
        rf=condition(clean)
        a=demodulate(rf['sample'],rf['good'],'guarded_interpolate')
        b=demodulate(rf['sample'],rf['good'],'guarded_interpolate',guard_limit=96)
        np.testing.assert_array_equal(a['sample'],b['sample'])
        np.testing.assert_array_equal(a['good'],b['good'])
        for limit in (64,97,96.0):
            with self.assertRaises(ValueError):demodulate(rf['sample'],rf['good'],'guarded_interpolate',guard_limit=limit)
        for width in (48,128):
            damaged=clean.copy();damaged[4000:4000+width]=512;rf=condition(damaged)
            b=demodulate(rf['sample'],rf['good'],'guarded_interpolate',guard_limit=96)
            self.assertEqual(b['repaired_intervals'],0)
            self.assertFalse(b['good'][4000:4000+width].all())
        valid=np.ones(8192,bool);valid[4000]=False;rf=condition(clean,valid)
        b=demodulate(rf['sample'],rf['good'],'guarded_interpolate',guard_limit=96)
        self.assertEqual(b['repaired_intervals'],0)
        self.assertFalse(b['good'][4000])

    def test_short_gap_and_provenance(self):
        v=np.arange(32,dtype=np.int64)*100;g=np.ones(32,bool);g[10:16]=False
        r,u,c=repair_intervals(v,g,np.ones(32,bool),v+500,'interpolate')
        np.testing.assert_array_equal(r,v)
        self.assertTrue(u.all());np.testing.assert_array_equal(c,~g)
        np.testing.assert_array_equal(g[10:16],False)

    def test_boundaries_support_and_budget(self):
        v=np.arange(64,dtype=np.int64);s=np.ones(64,bool)
        for a,b in [(0,3),(60,64),(20,37)]:
            g=s.copy();g[a:b]=False
            for mode in ('interpolate','wrap_clip'):
                _,u,c=repair_intervals(v,g,s,v,mode)
                np.testing.assert_array_equal(u,g);self.assertFalse(c.any())
        g=s.copy();g[20:36]=False
        _,u,c=repair_intervals(v,g,s,v,'interpolate');self.assertTrue(u.all());self.assertEqual(c.sum(),16)
        s[24]=False
        _,u,c=repair_intervals(v,g,s,v,'interpolate');np.testing.assert_array_equal(u,g)

    def test_good_samples_and_signed_rounding(self):
        v=np.array([-100,999,101],np.int64);g=np.array([1,0,1],bool)
        r,u,c=repair_intervals(v,g,np.ones(3,bool),v,'interpolate')
        np.testing.assert_array_equal(r,[-100,1,101])
        r,u,c=repair_intervals(v,g,np.ones(3,bool),v,'reject')
        np.testing.assert_array_equal(r,[-100,0,101]);np.testing.assert_array_equal(u,g)

    def test_clean_signal_and_repair_provenance(self):
        codes=synthesize(np.full(8192,40.),system='NTSC');rf=condition(codes)
        a=demodulate(rf['sample'],rf['good']);b=demodulate(rf['sample'],rf['good'],'guarded_interpolate')
        np.testing.assert_array_equal(a['sample'][1000:-1000],b['sample'][1000:-1000])
        self.assertFalse(b['repaired'].any())
        codes[4000:4006]=0;rf=condition(codes)
        b=demodulate(rf['sample'],rf['good'],'guarded_interpolate')
        self.assertTrue(b['repaired'].any())
        self.assertTrue((b['good']&~b['original_good']).any())
        self.assertTrue(b['good'][3500:4500].all())

    def test_long_loss_and_invalid_input_not_hidden(self):
        codes=synthesize(np.full(8192,40.),system='NTSC');codes[4000:4128]=0
        rf=condition(codes);b=demodulate(rf['sample'],rf['good'],'guarded_interpolate')
        self.assertEqual(b['repaired_intervals'],0)
        self.assertFalse(b['good'][4000:4100].any())
        codes=synthesize(np.full(8192,40.),system='NTSC');valid=np.ones(8192,bool);valid[4000]=False
        rf=condition(codes,valid);b=demodulate(rf['sample'],rf['good'],'guarded_interpolate')
        self.assertFalse(b['good'][4000]);self.assertEqual(b['repaired_intervals'],0)

if __name__=='__main__':unittest.main()
