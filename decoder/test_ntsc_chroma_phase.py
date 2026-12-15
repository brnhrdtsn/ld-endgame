import unittest
import numpy as np
from decoder.ntsc_chroma_phase import measure


class ChromaPhaseTests(unittest.TestCase):
    def test_arbitrary_origin_alternation_and_dc(self):
        phases=np.linspace(-np.pi,np.pi,33)
        x=20*np.sin(np.arange(910)[None,:]*np.pi/2+phases[:,None])+3
        r=measure(x,np.ones(x.shape,bool))
        self.assertTrue(r.good.all())
        self.assertLess(abs(np.angle(np.exp(1j*(r.phase-phases)))).max(),1e-12)
        np.testing.assert_allclose(r.amplitude,20,atol=1e-12)

    def test_bad_burst_does_not_hold_stale_phase(self):
        x=np.tile(20*np.sin(np.arange(910)*np.pi/2),(6,1)); good=np.ones(x.shape,bool)
        x[1]*=.1; x[2]=0; good[3,84]=False
        x[4,90]=np.nan
        x[5]=20*np.sin(np.arange(910)*np.pi/2+1.7)
        r=measure(x,good)
        np.testing.assert_array_equal(r.good,[True,False,False,False,False,True])
        self.assertAlmostEqual(r.phase[5],1.7)
