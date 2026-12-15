import unittest
from hps.rf_extent import validate_samples,playback_samples,MAX_RF_SAMPLES
from hps.audio_playback_owner import command_for
class FullExtentTests(unittest.TestCase):
 def test_complete_recording(self):
  n=66538438656
  self.assertEqual(playback_samples(samples=n),n)
  c=command_for('digital',151,None,'127.0.0.1','127.0.0.1',samples=n)
  self.assertEqual(c[c.index('--samples')+1],str(n));self.assertNotIn('--seconds',c)
  chunks=[min(2080000,n-i) for i in range(0,n,2080000)]
  self.assertEqual(sum(chunks),n);self.assertTrue(all(x%16==0 for x in chunks));self.assertLess(chunks[-1],2080000)
 def test_long_command_and_final_header(self):
  from hps.efm_rf_network import validate_header
  from host.rf_stream import HEADER,MAGIC
  n=66538438656;tail=n%2080000;seq=n//2080000;total=n-tail
  raw=HEADER.pack(MAGIC,seq,39900000+total,tail,tail*5//4,1,b'x'*32)
  self.assertEqual(validate_header(raw,seq,total,n)[:3],(tail,tail*5//4,True))
  c=command_for('digital',164,7200,'127.0.0.1','127.0.0.1',trace=True)
  self.assertIn('--trace',c);self.assertIn('7200',c)
  with self.assertRaises(ValueError):command_for('analog',164,60,'','',trace=True)
 def test_limits(self):
  for n in [0,-16,17,True,MAX_RF_SAMPLES+16]:
   with self.assertRaises(ValueError):validate_samples(n)
  self.assertEqual(validate_samples(MAX_RF_SAMPLES),MAX_RF_SAMPLES)
  self.assertEqual(playback_samples(seconds=7200),MAX_RF_SAMPLES)
  for args in [{},{'seconds':1,'samples':16},{'seconds':7201}]:
   with self.assertRaises(ValueError):playback_samples(**args)
  with self.assertRaises(ValueError):command_for('analog',1,None,'','',samples=16)
  with self.assertRaises(ValueError):command_for('digital',1,10,'','',samples=16)
if __name__=='__main__':unittest.main()
