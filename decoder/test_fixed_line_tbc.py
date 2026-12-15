import unittest
from fractions import Fraction
import numpy as np
from decoder.fixed_line_tbc import coordinates, refined_edges
from decoder.ntsc_sync import Pulse


class CoordinateTests(unittest.TestCase):
    def test_exact_rational_mapping_and_large_indices(self):
        for duration in (2422*256,2542*256+57,2662*256-1):
            for fraction in (0,1,127,255):
                left=((1<<63)+123)*256+fraction
                result=coordinates(left,left+duration)
                self.assertEqual(len(result),910)
                self.assertEqual(result[0],left)
                self.assertTrue(all(a<b for a,b in zip(result,result[1:])))
                for j,p in enumerate(result):
                    self.assertLessEqual(abs(Fraction(p-left)-Fraction(j*duration,910)),Fraction(1,2))

    def test_refinement_ambiguity_and_invalid_support(self):
        y=np.zeros(300,dtype=np.int64)
        y[10]=-70000; y[11:200]=-140000
        good=np.ones(300,bool)
        sync={'pulses':[Pulse(1,11,200)]}
        point,valid=refined_edges(y,good,sync)[11]
        self.assertTrue(valid)
        self.assertEqual(point,10*256+44)
        good[10]=False
        self.assertFalse(refined_edges(y,good,sync)[11][1])
        good[:]=True; y[7]=-100000; y[8]=0
        self.assertFalse(refined_edges(y,good,sync)[11][1])

    def test_bad_intervals(self):
        for pair in ((0,100),(100,0),(-1,2542*256),(1<<72,(1<<72)+2542*256)):
            with self.assertRaises(ValueError): coordinates(*pair)


if __name__=='__main__': unittest.main()
