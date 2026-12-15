import unittest
import numpy as np
from decoder.ntsc_rgb_fields import assemble_fields


class RGBFieldTests(unittest.TestCase):
    def test_field_slots_preserve_holes_and_parity(self):
        rgb=np.full((4,910,3),.5); good=np.ones((4,910),bool)
        d=np.array([[10,1,21,0,1,1,0],[20,1,23,0,1,1,0],
                    [30,2,21,1,1,1,0],[40,3,21,0,0,1,0]])
        fields=assemble_fields(rgb,good,d)
        self.assertEqual(set(fields),{(1,0),(2,1)})
        self.assertFalse(fields[(1,0)]['valid'][1].any())
        self.assertTrue(fields[(1,0)]['valid'][0].all())
        d[1,2]=21
        with self.assertRaises(ValueError): assemble_fields(rgb,good,d)
