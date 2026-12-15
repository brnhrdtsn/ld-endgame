import unittest
import numpy as np
from decoder.fixed_analog_audio import coefficients,demod,decode,quantize_pcm


class FixedAudioTests(unittest.TestCase):
    def test_pcm_rounding_saturation_and_storage_guard_bits(self):
        for bits in (16,18,24):
            step=1<<(24-bits)
            values=np.arange(-(1<<23),(1<<23),step,dtype=np.int64)
            if bits==24:values=values[::251]
            for offset in (-step//2,0,step//2-1,step//2):
                x=np.clip(values+offset,-(1<<23),(1<<23)-1)
                expected=np.floor(x.astype(float)/step+.5)
                expected=np.clip(expected,-(1<<(bits-1)),(1<<(bits-1))-1)
                np.testing.assert_array_equal(quantize_pcm(x,bits),expected)
            self.assertEqual(int(quantize_pcm(np.array([(1<<23)-1]),bits)[0]),(1<<(bits-1))-1)
            self.assertEqual(int(quantize_pcm(np.array([-(1<<23)]),bits)[0]),-(1<<(bits-1)))

    def test_coefficient_and_accumulator_bounds(self):
        common,channel,low,res,(b0,b1,a1),osc,steps=coefficients()
        for taps,width in ((common,11),(channel,18),(low,24)):
            np.testing.assert_array_equal(taps,taps[::-1])
            self.assertEqual(int(taps.sum()),1<<17)
            self.assertLess(int(np.max(np.abs(taps))),1<<17)
            self.assertLess(int(np.abs(taps).sum())*(1<<(width-1)),1<<55)
        self.assertLess(int(np.abs(res).sum())*(1<<23),1<<55)
        self.assertEqual(b0+b1+a1,1<<17)
        self.assertTrue(0<a1<(1<<17))
        self.assertGreater(b1*(1<<17)+a1*b0,0)  # positive decaying IIR impulse
        self.assertEqual(len(osc),4096)
        self.assertTrue(np.all((steps>0)&(steps<(1<<31))))

    def test_phase_wrap_quadrants_and_deviation_scale(self):
        for hz in (-150000,-50000,0,50000,150000):
            phase=np.arange(2000)*2*np.pi*hz/400000+1.17
            i=np.rint(16000*np.cos(phase)).astype(np.int64)
            q=np.rint(16000*np.sin(phase)).astype(np.int64)
            pcm,good=demod(i,q,np.ones(len(i),bool))
            self.assertFalse(good[0]);self.assertTrue(good[1:].all())
            measured=pcm[1:]*200000/8388608
            self.assertLess(abs(float(measured.mean())-hz),1)
            # Integer vectoring leaves a small unfiltered high-frequency ripple;
            # this budget is before the 20kHz audio filter and deemphasis.
            self.assertLess(float(np.sqrt(np.mean((measured-hz)**2))),16)
        pcm,good=demod(np.zeros(100,np.int64),np.zeros(100,np.int64),np.ones(100,bool))
        self.assertFalse(good.any());self.assertFalse(pcm.any())

    def test_unsigned_adc_rails_without_carriers(self):
        # DC at either ADC rail must not turn into an apparently valid carrier.
        for code in (0,511,512,1023):
            for bits in (18,24):
                pcm,good=decode(np.full(200000,code,np.int64),history_bits=bits)
                self.assertEqual(pcm.shape,(240,2))
                self.assertFalse(good.any());self.assertFalse(pcm.any())


if __name__=='__main__':unittest.main()
