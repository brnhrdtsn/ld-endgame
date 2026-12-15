import unittest
import numpy as np
from decoder.ntsc_early_burst import predict, early_correct, schedule
from decoder.fixed_line_tbc import coordinates


class EarlyTests(unittest.TestCase):
    def fixture(self):
        edges=np.arange(9,dtype=np.int64)*650752
        b=np.column_stack((edges[:-1],edges[1:]))
        t=np.zeros((8,7),np.uint64); t[:,4]=2; t[0,6]=1
        q=np.ones(8,bool); q[0]=False
        return b,t,q

    def test_prediction_has_no_future_edge_dependency(self):
        b,_,_=self.fixture(); d=predict(b)
        b[3:,1]+=500
        np.testing.assert_array_equal(predict(b)[:4],d[:4])
        b[2,1]-=1000
        self.assertEqual(predict(b)[3],round(2542.222222222*256))

    def test_tone_acquisition_and_weak_pilot(self):
        b,t,q=self.fixture()
        def sample(p):
            value=np.rint(20*4096*np.sin(p/256*2*np.pi*227.5/2542)).astype(np.int64)
            return value,np.ones(20,bool)
        p,a,pairs,tags,pilots=early_correct(b,t,q,sample)
        self.assertFalse(a[0]); self.assertGreater(a.sum(),2)
        self.assertFalse(a[-1]); self.assertFalse(pairs[-1])
        def weak(p):
            v,g=sample(p)
            if b[4,0]<=p[0]<b[4,1]: v[:]=0
            return v,g
        _,a,pairs,tags,_=early_correct(b,t,q,weak)
        self.assertFalse(a[3]); self.assertFalse(a[4])
        self.assertFalse(pairs[4]); self.assertEqual(tags[4,4],3)

    def test_schedule_capacity_and_expiry(self):
        b,_,_=self.fixture()
        p=np.array([coordinates(int(a),int(z)) for a,z in b])
        pilots=p[:,84:104]
        normal=schedule(p,pilots,b)
        self.assertEqual(normal['lines'],len(b))
        self.assertEqual(normal['expired_lines'],0)
        stalled=schedule(p,pilots,b,extra_stall_clocks=2400)
        self.assertGreater(stalled['expired_lines'],0)
        self.assertGreater(stalled['max_support_age_samples'],4096)
