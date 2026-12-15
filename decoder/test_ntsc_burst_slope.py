import unittest
import numpy as np
from decoder.ntsc_burst_slope import correct


class SlopeTests(unittest.TestCase):
    def fixture(self):
        starts=np.arange(5,dtype=np.int64)*650752
        boundaries=np.column_stack((starts[:-1],starts[1:]))
        p=boundaries[:,0,None]+np.rint(np.arange(910)*650752/910).astype(np.int64)
        tags=np.zeros((4,7),np.uint64); tags[:,4]=2
        return p,boundaries,tags,np.array([False,True,True,True])

    def test_affine_and_rounding(self):
        p,b,t,q=self.fixture(); original=p.copy()
        r,a,pairs=correct(p,b,t,q)
        self.assertTrue(np.all(a==[True,True,True,False]))
        self.assertTrue(np.all(pairs==[False,True,True,False]))
        self.assertLessEqual(np.max(abs(r-p)),1)
        np.testing.assert_array_equal(p,original)
        # A deliberately changed next anchor produces an independently derived slope.
        p[1]+=128
        r,a,_=correct(p,b,t,q)
        anchor=(p[0,93]+p[0,94])/2
        span=(p[1,93]+p[1,94])/2-anchor
        expected=anchor+(np.arange(910)-93.5)*span/910
        self.assertLessEqual(np.max(abs(r[0]-expected)),.5)

    def test_weak_gap_origin_and_missing_interval(self):
        for kind in ('weak','gap','origin','missing','field'):
            p,b,t,q=self.fixture()
            if kind=='weak': t[1,4]=3
            if kind=='gap': t[1,6]=1
            if kind=='origin': t[1,5]=1
            if kind=='missing': b[1,0]+=256
            if kind=='field': q[1]=False
            r,a,pairs=correct(p,b,t,q)
            self.assertFalse(a[0],kind); self.assertFalse(pairs[1],kind)
            np.testing.assert_array_equal(r[0],p[0])

    def test_bad_shape(self):
        p,b,t,q=self.fixture()
        with self.assertRaises(ValueError): correct(p[:,:909],b,t,q)
