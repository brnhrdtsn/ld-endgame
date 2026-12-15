import unittest
import numpy as np
from decoder.rf_level import RelativePowerGate
from decoder.fixed_video_fm import demodulate_centered_q4


class RFLevelTests(unittest.TestCase):
    def test_causal_chunking_reset_and_bounds(self):
        rng=np.random.default_rng(42)
        p=rng.integers(0,1<<28,10000,dtype=np.int64);s=np.ones(len(p),bool);s[2048]=False
        a=RelativePowerGate();expected=a(p,s)
        b=RelativePowerGate();actual=np.concatenate([b(p[k:k+73],s[k:k+73]) for k in range(0,len(p),73)])
        np.testing.assert_array_equal(actual,expected)
        self.assertEqual(a.reference,b.reference)
        b.reset();np.testing.assert_array_equal(b(p,s),expected)
        for bad in ([-1],[1<<37],[1.5]):
            with self.assertRaises(ValueError): b(bad,[True])

    def test_long_residual_dropout_cannot_train_reference_down(self):
        gate=RelativePowerGate();gate(np.full(2048,1<<28),np.ones(2048,bool))
        reference=gate.reference
        # Above absolute floor, below relative threshold: even a long residual
        # carrier must remain a dropout, rather than become the new normal.
        self.assertFalse(gate(np.full(200000,1<<22),np.ones(200000,bool)).any())
        self.assertEqual(gate.reference,reference)
        self.assertTrue(gate(np.full(4096,1<<28),np.ones(4096,bool)).all())

    def test_invalid_support_does_not_train_and_floor_holds(self):
        gate=RelativePowerGate()
        self.assertFalse(gate(np.full(2048,1<<30),np.zeros(2048,bool)).any())
        self.assertEqual(gate.reference,0)
        self.assertFalse(gate(np.full(2048,gate.FLOOR-1),np.ones(2048,bool)).any())

    def test_fm_weak_carrier_dropout_noise_and_recovery(self):
        n=40000;t=np.arange(n);amp=np.full(n,60.0);amp[10000:14000]=0; amp[20000:24000]=3
        rng=np.random.default_rng(12)
        x=np.rint(32*(amp*np.cos(2*np.pi*8.1e6*t/40e6)+rng.normal(0,1,n))).astype(np.int64)
        good=np.ones(n,bool);good[30000]=False
        a=demodulate_centered_q4(x,good,power_qualifier=RelativePowerGate())
        self.assertTrue(a['good'][2000:9000].all())
        self.assertFalse(a['good'][10200:13800].any())
        self.assertFalse(a['good'][20200:23800].any())
        self.assertFalse(a['good'][29950:30050].any())
        self.assertTrue(a['good'][31000:38000].all())
        self.assertLess(abs(float(np.mean(a['sample'][2000:9000]/4096))),.05)
        clean=np.rint(32*60*np.cos(2*np.pi*8.1e6*t/40e6)).astype(np.int64)
        c=demodulate_centered_q4(clean,power_qualifier=RelativePowerGate())
        self.assertLess(float(np.sqrt(np.mean((c['sample'][2000:9000]/4096)**2))),.25)

    def test_strong_to_residual_carrier_and_noise_only(self):
        n=200000;t=np.arange(n);amp=np.full(n,350.0);amp[20000:180000]=50
        x=np.rint(32*amp*np.cos(2*np.pi*8.1e6*t/40e6)).astype(np.int64)
        a=demodulate_centered_q4(x,power_qualifier=RelativePowerGate())
        self.assertTrue(a['good'][2000:18000].all())
        self.assertFalse(a['good'][21000:179000].any())
        self.assertTrue(a['good'][182000:190000].all())
        fixed_low=demodulate_centered_q4(x,power_qualifier=lambda p,s: s & (p>=RelativePowerGate.FLOOR))
        self.assertTrue(fixed_low['good'][21000:179000].all())
        noise=np.rint(32*np.random.default_rng(83).normal(0,5,n)).astype(np.int64)
        b=demodulate_centered_q4(noise,power_qualifier=RelativePowerGate())
        self.assertFalse(b['good'].any())


if __name__=='__main__': unittest.main()
