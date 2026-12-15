import unittest
import numpy as np
from decoder.fixed_resampler import coefficients, evaluate, SCALE


class FixedResamplerTests(unittest.TestCase):
    def test_all_phases_dc_and_coefficient_range(self):
        table=coefficients()
        self.assertEqual(table.shape,(256,96))
        np.testing.assert_array_equal(table.sum(axis=1),np.full(256,SCALE))
        self.assertLess(np.max(abs(table)),1<<17)
        for phase in range(256):
            level=(-8388608,-163840,0,409600,8388607)[phase%5]
            self.assertEqual(evaluate(np.full(96,level),phase),(level,False))

    def test_impulse_and_saturation(self):
        for phase in (0,127,255):
            table=coefficients()[phase]
            for tap in (0,47,48,95):
                impulse=np.zeros(96,np.int64)
                impulse[tap]=SCALE
                self.assertEqual(evaluate(impulse,phase),(int(table[tap]),False))
            maximum=np.where(table >= 0,8388607,-8388608)
            self.assertEqual(evaluate(maximum,phase),(8388607,True))
            minimum=np.where(table >= 0,-8388608,8388607)
            self.assertEqual(evaluate(minimum,phase),(-8388608,True))

    def test_input_contract(self):
        for data,phase in ((np.zeros(95),0),(np.full(96,8388608),0),(np.zeros(96),256)):
            with self.assertRaises(ValueError): evaluate(data,phase)


if __name__ == '__main__': unittest.main()
