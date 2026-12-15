import unittest
import numpy as np
from decoder.fixed_burst import Lock,measure,wrap,MEASURED,HOLDOVER,UNLOCKED,ACQUIRING


class BurstTests(unittest.TestCase):
    def test_measure_quality_and_dc_rejection(self):
        angle=np.arange(20)*np.pi/2
        for phase in np.linspace(-np.pi,np.pi,73):
            samples=np.rint((37+20*np.sin(angle+phase))*4096).astype(np.int64)
            result=measure(samples)
            self.assertTrue(result['good'])
            self.assertLess(abs(wrap(result['phase']-round(phase*65536/(2*np.pi))))*360/65536,.04)
        self.assertFalse(measure(np.zeros(20,np.int64))['good'])
        self.assertFalse(measure(np.rint(4*np.sin(angle)*4096).astype(np.int64))['good'])
        good=np.ones(20,bool); good[7]=False
        self.assertFalse(measure(samples,good)['good'])
        with self.assertRaises(ValueError): measure(np.zeros(19,np.int64))

    def test_holdover_and_same_origin_recovery(self):
        lock=Lock()
        def step(phase,good=True,gap=False):
            raw=wrap(phase+(32768*lock.flip if not gap else 0))
            return lock.update(raw,good,gap)
        self.assertEqual(step(32760)[1],ACQUIRING)
        self.assertEqual(step(-32760)[1],ACQUIRING)
        self.assertEqual(step(32764)[1:],(MEASURED,True))
        origin=lock.reference
        self.assertEqual(step(0,False)[1],HOLDOVER)
        self.assertEqual(step(0,False)[1],HOLDOVER)
        self.assertEqual(step(0,False)[1],UNLOCKED)
        for _ in range(2): self.assertEqual(step(32700)[1],ACQUIRING)
        self.assertEqual(step(32700)[1:],(MEASURED,False))
        self.assertEqual(lock.reference,origin)
        for _ in range(2): self.assertEqual(step(10000)[1],ACQUIRING)
        self.assertEqual(step(10000)[1:],(MEASURED,True))
        self.assertEqual(step(10000,gap=True)[1],ACQUIRING)


if __name__=='__main__': unittest.main()
