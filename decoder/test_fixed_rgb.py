import unittest
import numpy as np
from decoder.fixed_ntsc_rgb import decode,oscillator,coefficients,matrix,rounded
from decoder.ntsc_rgb_fixture import bars
from decoder.ntsc_rgb import decode as floating


class FixedRGBTests(unittest.TestCase):
    def test_rounding_and_coefficient_dc(self):
        np.testing.assert_array_equal(rounded(np.arange(-5,6),1),[-2,-2,-1,-1,0,0,1,1,2,2,3])
        self.assertEqual(coefficients().sum(),131072)
        np.testing.assert_array_equal(coefficients(),coefficients()[::-1])

    def test_burst_threshold_and_missing_support(self):
        x=np.tile(np.array([0,32768,0,-32768]*228)[:910],(5,1))
        x[1]=x[1]*32767//32768; x[2]=0
        good=np.ones(x.shape,bool); good[3,84]=False; good[4,400]=False
        r=decode(np.zeros_like(x),x,x,good)
        np.testing.assert_array_equal(r['burst_good'],[True,False,False,False,True])
        self.assertFalse(r['valid'][4,384:417].any())
        self.assertTrue(np.all(r['u'][1:4]==0))

    def test_modes_hue_and_fallback(self):
        f=bars(); x=np.floor(f['composite']*4096+.5).astype(np.int64)
        y=np.floor(f['y']*4096+.5).astype(np.int64); c=np.floor(f['c']*4096+.5).astype(np.int64)
        good=np.ones(x.shape,bool); x[3,84:104]=0
        for black in (0,7.5):
            r=decode(y,c,x,good,black_ire=black); ref=floating(y/4096,c/4096,x/4096,good,black_ire=black)
            np.testing.assert_array_equal(r['valid'],ref.valid)
            self.assertLess(abs(r['rgb']/65536-ref.rgb).max(),.001)
            self.assertTrue(np.all(r['rgb'][3,:,0]==r['rgb'][3,:,1]))

    def test_full_signed_range_and_unclipped_output(self):
        f=bars(); x=np.floor(f['composite']*4096+.5).astype(np.int64)
        good=np.ones(x.shape,bool)
        for rail in (-(1<<31),(1<<31)-1):
            y=np.full(x.shape,rail,np.int64)
            c=np.tile(np.array([rail,0,-rail-1,0]*228)[:910],(len(x),1))
            r=decode(y,c,x,good)
            self.assertLess(abs(r['rgb']).max(),1<<39)
            self.assertGreater(abs(r['rgb']).max(),65536)
        with self.assertRaises(ValueError): decode(y.astype(float),c,x,good)
        with self.assertRaises(ValueError): decode(y,c,x*(1<<20),good)

    def test_oscillator_wrap_quadrants(self):
        for p in (-32768,-16384,0,16384,32767):
            s,c=oscillator(p)
            self.assertLess(abs(s/65536-np.sin(p*2*np.pi/65536)),.00032)
            self.assertLess(abs(c/65536-np.cos(p*2*np.pi/65536)),.00032)
            self.assertEqual(oscillator(p),oscillator(p+65536))
