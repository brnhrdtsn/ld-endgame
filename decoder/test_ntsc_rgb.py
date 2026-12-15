import unittest
import numpy as np
from decoder.ntsc_rgb import decode, rgb_from_yuv
from decoder.ntsc_rgb_fixture import bars


class RGBTests(unittest.TestCase):
    def test_hue_phase_and_setup(self):
        for black in (0,7.5):
            for phase in np.linspace(-np.pi,np.pi,9):
                f=bars(phase=phase,black=black)
                r=decode(f['y'],f['c'],f['composite'],np.ones(f['y'].shape,bool),black_ire=black)
                self.assertTrue(r.burst_good.all())
                self.assertLess(abs(r.rgb[f['interior']]-f['rgb'][f['interior']]).max(),.0002)

    def test_burst_loss_noise_and_reacquisition(self):
        f=bars(); x=f['composite'].copy(); good=np.ones(x.shape,bool)
        x[1,84:104]=0; x[2,84:104]*=.1
        x[3,84:104]+=np.random.default_rng(22).normal(0,20,20)
        good[4,90]=False
        # A new arbitrary burst origin on the next line is independently measured.
        replacement=bars(phase=2.3)
        x[5]=replacement['composite'][5]; f['c'][5]=replacement['c'][5]
        r=decode(f['y'],f['c'],x,good)
        self.assertFalse(r.burst_good[1:5].any())
        self.assertTrue(r.burst_good[0] and r.burst_good[5])
        self.assertFalse(r.valid[1:5].any())
        self.assertTrue(np.all(r.rgb[1:5,:,0]==r.rgb[1:5,:,1]))
        self.assertLess(abs(r.rgb[5,f['interior'][5]]-f['rgb'][5,f['interior'][5]]).max(),.0002)

    def test_invalid_support_and_nonfinite(self):
        f=bars(); good=np.ones(f['y'].shape,bool); good[0,400]=False
        f['c'][1,500]=np.nan
        r=decode(f['y'],f['c'],f['composite'],good)
        self.assertFalse(r.valid[0,384:417].any())
        self.assertFalse(r.valid[1,484:517].any())
        self.assertTrue(r.valid[0,383] and r.valid[0,417])
        self.assertTrue(np.isfinite(r.rgb).all())

    def test_explicit_setup_and_unclipped_output(self):
        with self.assertRaises(ValueError): rgb_from_yuv(50,0,0,black_ire=5)
        self.assertTrue(np.all(rgb_from_yuv(7.5,0,0)==0))
        self.assertTrue(np.all(rgb_from_yuv(100,0,0)==1))
        self.assertGreater(rgb_from_yuv(100,0,50)[0],1)
