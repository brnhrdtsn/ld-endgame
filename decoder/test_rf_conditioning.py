import tempfile,unittest
from pathlib import Path
import numpy as np
from scipy import signal
from decoder.rf_conditioning import coefficients,condition,read_lds,demodulate

class RFConditioningTests(unittest.TestCase):
    def test_coefficients_and_range(self):
        h=coefficients()
        np.testing.assert_array_equal(h,h[::-1])
        self.assertEqual(len(h),97)
        # Full ADC range, all sign combinations: Q4 result fits signed 17 bits.
        self.assertLess((1023*abs(h).sum()+4096)//8192,65536)
        self.assertTrue(np.all(abs(h)<131072))
        f,H=signal.freqz(h/131072,worN=65536,fs=40e6)
        db=20*np.log10(np.maximum(abs(H),1e-15))
        self.assertLess(db[f<=2.9e6].max(),-50)
        self.assertLess(abs(db[(f>=4.52e6)&(f<=12.7e6)]).max(),.2)
    def test_bounded_lds_reader(self):
        with tempfile.TemporaryDirectory() as d:
            p=Path(d)/'x.lds';p.write_bytes(bytes.fromhex('00001803ff')*2)
            np.testing.assert_array_equal(read_lds(p,4,4),[0,1,512,1023])
            with self.assertRaises(ValueError):read_lds(p,1,4)
            with self.assertRaises(ValueError):read_lds(p,4,8)
    def test_impulse_and_validity(self):
        x=np.full(512,512);x[200]=1023
        a=condition(x);h=coefficients()
        expected=(np.convolve(2*x-1023,h)+4096)>>13
        np.testing.assert_array_equal(a['sample'],expected[48:len(x)])
        good=np.ones(len(x),bool);good[250]=False
        b=condition(x,good)
        self.assertFalse(b['good'][202:299].any())
        self.assertTrue(b['good'][299:].all())
        self.assertEqual(len(demodulate(x)['sample']),len(x)-144)

if __name__=='__main__':unittest.main()
