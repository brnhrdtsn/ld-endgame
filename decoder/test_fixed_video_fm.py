import unittest
import numpy as np
from decoder.fixed_video_fm import coefficients,demodulate,angle
from decoder.video_fm import demodulate as floating,synthesize


class FixedVideoFMTests(unittest.TestCase):
    def test_coefficient_symmetry_and_bounds(self):
        h,l=coefficients()
        np.testing.assert_array_equal(h,-h[::-1])
        np.testing.assert_array_equal(h[1::2],0)
        np.testing.assert_array_equal(l,l[::-1])
        self.assertEqual(int(l.sum()),131072)
        for k in (h,l): self.assertLess(int(abs(k).max()),1<<17)
        self.assertLess((1023*int(abs(h).sum())+4096)>>13,1<<17)

    def test_independent_carrier_and_video_levels(self):
        n=np.arange(32768)
        # Independent direct carrier: no shared synthesizer frequency mapping.
        rf=np.rint(511.5+400*np.cos(2*np.pi*8200000*n/40000000))
        a=demodulate(rf);self.assertLess(abs(a['sample'][a['good']].mean()/4096-100000*140/1700000),.03)
        for level in (-40,0,50,100):
            a=demodulate(synthesize(np.full(len(n),level),system='NTSC'))
            err=a['sample'][a['good']]/4096-level
            self.assertLess(abs(err.mean()),.03);self.assertLess(np.sqrt(np.mean(err*err)),.25)

    def test_bandwidth_and_floating_reference(self):
        n=np.arange(32768)
        for tone in (100000,1000000,3000000,4000000):
            levels=30+20*np.sin(2*np.pi*tone*n/40e6)
            rf=synthesize(levels,system='NTSC');a=demodulate(rf);b=floating(rf,system='NTSC',cutoff_hz=5200000)
            j=a['index'];ok=a['good']&b.valid[j]
            error=a['sample'][ok]/4096-b.ire[j[ok]]
            self.assertLess(np.sqrt(np.mean(error*error)),.025)
            truth=a['sample'][ok]/4096-levels[j[ok]]
            self.assertLess(np.sqrt(np.mean(truth*truth)),.3)

    def test_support_dropout_and_reacquisition(self):
        n=32768;amp=np.full(n,.8);amp[12000:14000]=0
        rf=synthesize(np.zeros(n),system='NTSC',amplitude=amp)
        good=np.ones(n,bool);good[20000]=False
        a=demodulate(rf,good)
        self.assertFalse(a['good'][:95].any())
        self.assertFalse(a['good'][12100:13900].any())
        self.assertFalse(a['good'][19904:20096].any())
        self.assertTrue(a['good'][21000:22000].all())
        self.assertFalse(demodulate(np.full(n,512))['good'].any())
        self.assertEqual(len(a['sample']),n-96)

    def test_configurable_fixed_threshold(self):
        n=np.arange(32768)
        rf=np.rint(511.5+60*np.cos(2*np.pi*8100000*n/40000000))
        old=demodulate(rf);low=demodulate(rf,power_min=1507052)
        self.assertFalse(old['good'][1000:].any())
        self.assertTrue(low['good'][1000:].all())
        self.assertLess(abs(float(low['sample'][1000:].mean()/4096)),.03)
        for bad in (0,-1,1<<37,1.5):
            with self.assertRaises(ValueError):demodulate(rf,power_min=bad)

    def test_cordic_quadrants(self):
        # Angular error is bounded independently of the FM stimulus generator.
        theta=np.linspace(-np.pi,np.pi,8192,endpoint=False)
        x=np.rint(16000*np.cos(theta)).astype(np.int64);y=np.rint(16000*np.sin(theta)).astype(np.int64)
        measured=angle(x,y)*2*np.pi/2**24
        error=(measured-np.arctan2(y,x)+np.pi)%(2*np.pi)-np.pi
        self.assertLess(float(abs(error).max()),.001)


if __name__=='__main__':unittest.main()
