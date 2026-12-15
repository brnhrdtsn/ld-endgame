"""Known-reference checks for the offline causal sync FIR experiment."""
import unittest
import numpy as np
from scipy.signal import firwin
from decoder.ntsc_sync import recover
H=firwin(65,500000,fs=40000000)
def filtered(x):return np.convolve(x,H)[:len(x)]
def crossing(x,near):
 k=np.flatnonzero((x[:-1]>=-20)&(x[1:]< -20));j=k[np.argmin(abs(k-near))]
 return j+(-20-x[j])/(x[j+1]-x[j])
class SyncFilterTests(unittest.TestCase):
 def test_known_delay_and_midpoint(self):
  x=np.zeros(1000);x[300:488]=-40
  self.assertAlmostEqual(crossing(filtered(x),332)-32,299.5,places=10)
  self.assertAlmostEqual(H.sum(),1,places=12)
  np.testing.assert_allclose(H,H[::-1],rtol=0,atol=1e-16)
 def test_split_pulse_recovery(self):
  x=np.zeros(1000);x[300:488]=-40;x[388:391]=-10
  self.assertEqual([p.kind for p in recover(x)['pulses']],[2,2])
  self.assertEqual([p.kind for p in recover(filtered(x))['pulses']],[1])
 def test_equalizing_and_vertical_widths(self):
  for width,kind in [(92,2),(188,1),(1084,3)]:
   x=np.zeros(2000);x[300:300+width]=-40
   pulses=recover(filtered(x))['pulses'];self.assertEqual(len(pulses),1);self.assertEqual(pulses[0].kind,kind)
 def test_noise_timing(self):
  rng=np.random.default_rng(20261028);a=[];b=[]
  for _ in range(200):
   x=np.zeros(1000);x[300:488]=-40;x+=rng.normal(0,4,len(x))
   a.append(crossing(x,300)-299.5);b.append(crossing(filtered(x),332)-32-299.5)
  # Measure rather than assume that white-noise edge jitter is improved.
  print('white noise timing RMS samples:',np.std(a),np.std(b))
  # An ideal sharp step loses slope: filtering is not universally better timing.
  self.assertGreater(np.std(b),np.std(a));self.assertLess(np.std(b),1.0)
 def test_field_parity_and_missing_pulses(self):
  from decoder.ntsc_fields import generate
  for disturbed in (False,True):
   f=generate(fields=3,jitter_us=.65 if disturbed else 0,rate_ppm=700 if disturbed else 0,missing_h=(60,61) if disturbed else (),missing_vertical=((1,8),) if disturbed else ())
   r=recover(filtered(f['truth_ire']))
   expected=[0,2] if disturbed else [0,1,2]
   self.assertEqual(len(r['fields']),len(expected))
   for found,j in zip(r['fields'],expected):
    self.assertTrue(found['parity_known']);self.assertEqual(found['parity'],j%2)
    self.assertLess(abs(found['start']-32-f['field_starts'][j]),8)
   self.assertEqual(sum(p['missed'] for p in r['lines']),2 if disturbed else 0)
 def test_invalid_support_dilation(self):
  good=np.ones(1000,np.int64);good[300]=0
  valid=np.convolve(good,np.ones(65,np.int64))[:len(good)]==65
  self.assertFalse(valid[:64].any());self.assertFalse(valid[300:365].any());self.assertTrue(valid[365:].all())
if __name__=='__main__':unittest.main()
