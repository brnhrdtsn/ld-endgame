import unittest
import numpy as np
from decoder.fixed_audio_tbc import coefficients,kernel,interpolate,OFFSETS


class FixedAudioTBCTests(unittest.TestCase):
    def test_coefficient_bounds_and_frequency_error(self):
        table=coefficients()
        np.testing.assert_array_equal(table.sum(axis=2),np.tile([1<<21,0,0,0],(16,1)))
        self.assertLess(int(np.max(np.abs(table).sum(axis=1))),1<<23)
        self.assertLess(int(np.max(np.abs(table).sum(axis=(1,2))))*32768,1<<47)
        worst=0.
        for fixed in range(0,1<<20,997):
            phase,sub=divmod(fixed,65536)
            coeff=table[phase,3].copy()
            for j in (2,1,0):coeff=((coeff*sub+32768)>>16)+table[phase,j]
            for hz in (1000,3000,10000,15000,18000):
                error=abs(np.sum((coeff/2**21-kernel(fixed/2**20))*
                                  np.exp(2j*np.pi*hz*OFFSETS/48000)))*32767
                worst=max(worst,float(error))
        self.assertLess(worst,1.)  # less than one PCM16 LSB at full-scale amplitude

    def test_dc_rails_masks_and_unsupported_positions(self):
        pcm=np.tile([32767,-32768],(128,1));good=np.ones_like(pcm,bool)
        positions=64+np.arange(0,1,1/257)
        out,valid,_=interpolate(pcm,good,positions,np.ones(len(positions),bool))
        self.assertTrue(valid.all())
        np.testing.assert_array_equal(out,np.tile([32767,-32768],(len(positions),1)))
        good[60,0]=False
        out,valid,_=interpolate(pcm,good,np.array([64.,0.,127.,64.]),np.array([True,True,True,False]))
        np.testing.assert_array_equal(valid,[[False,True],[False,False],[False,False],[False,False]])
        self.assertTrue((out[~valid]==0).all())

if __name__=='__main__':unittest.main()
