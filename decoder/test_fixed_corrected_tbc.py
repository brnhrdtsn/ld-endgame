import unittest
from fractions import Fraction
import numpy as np
from decoder.fixed_resampler import coefficients
from decoder.fixed_corrected_tbc import source_shift, DENOMINATOR


class CorrectionTests(unittest.TestCase):
    def test_signed_scaling_and_rounding(self):
        for duration in (2422*256,2542*256+127,2662*256+255):
            for phase in (-32768,-8192,-1,0,1,8192,32767):
                value=Fraction(duration*phase,DENOMINATOR)
                actual=source_shift(duration,phase)
                self.assertLessEqual(abs(value-actual),Fraction(1,2))
                self.assertEqual(actual,-source_shift(duration,-phase))
        self.assertEqual(source_shift(DENOMINATOR//2,1),1)
        self.assertEqual(source_shift(DENOMINATOR//2,-1),-1)

    def test_phase_to_source_coordinate(self):
        # A quarter turn at 4*fsc is exactly one output pixel's source spacing.
        duration=2542*256
        self.assertLessEqual(abs(source_shift(duration,16384)-Fraction(duration,910)),Fraction(1,2))
        self.assertEqual(source_shift(duration,0),0)

    def test_original_source_tone_alignment(self):
        # Known source phase, independent of the pilot estimator/lock oracle.
        table=coefficients()
        pixels=np.arange(84,104,dtype=np.int64)
        angle=pixels*np.pi/2
        basis=np.column_stack((np.sin(angle),np.cos(angle),np.ones(20)))
        for duration in (2422*256,2542*256+127,2662*256):
            for phase in (-2.8,-.7,.7,2.8):
                wave=np.rint((7+20*np.sin(np.arange(4000)*2*np.pi*(910/4)/(duration/256)+phase))*4096).astype(np.int64)
                shift=source_shift(duration,round(-phase*65536/(2*np.pi)))
                positions=(pixels*duration+455)//910+shift
                support=positions[:,None]//256+np.arange(-47,49)
                values=(np.sum(wave[support]*table[positions%256],axis=1)+65536)//131072
                fit=np.linalg.lstsq(basis,values/4096,rcond=None)[0]
                self.assertLess(abs(np.degrees(np.arctan2(fit[1],fit[0]))),.12)
                self.assertAlmostEqual(float(np.hypot(fit[0],fit[1])),20,delta=.04)


if __name__=='__main__': unittest.main()
