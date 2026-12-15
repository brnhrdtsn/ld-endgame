import ast,shutil,subprocess,tempfile,unittest
from pathlib import Path
import numpy as np
from host.rf_flac import FlacRF,pack_pcm16,time_samples
class FlacTests(unittest.TestCase):
 def test_times(self):
  self.assertEqual(time_samples('10:00'),24000000000);self.assertEqual(time_samples('150'),6000000000);self.assertEqual(time_samples('00:10:00'),24000000000)
  for s in ['-1','nan','1:60','1.5:00','0.00000001']:
   with self.assertRaises(ValueError):time_samples(s)
 def test_pack_and_precision(self):
  codes=np.arange(1024,dtype=np.int32);raw=((codes-512)*64).astype('<i2').tobytes();b=pack_pcm16(raw)
  # Independent integer bitstream, rather than mirroring array packing operations.
  expected=b''.join(sum(int(codes[i+j])<<(30-10*j) for j in range(4)).to_bytes(5,'big') for i in range(0,1024,4))
  self.assertEqual(b,expected)
  with self.assertRaises(ValueError):pack_pcm16(np.array([1,0,0,0],dtype='<i2').tobytes())
  with self.assertRaises(ValueError):pack_pcm16(b'123')
 @unittest.skipUnless(shutil.which('ffmpeg') and shutil.which('ffprobe'),'FFmpeg required')
 def test_containers_seek_eof_and_cleanup(self):
  rng=np.random.default_rng(571);codes=rng.integers(0,1024,262144,dtype=np.int32);pcm=((codes-512)*64).astype('<i2').tobytes()
  with tempfile.TemporaryDirectory() as folder:
   for container,suffix in [('flac','.flac'),('ogg','.ldf')]:
    path=Path(folder)/('fixture'+suffix)
    subprocess.run([shutil.which('ffmpeg'),'-v','error','-f','s16le','-ar','40000','-ac','1','-i','pipe:0','-c:a','flac','-f',container,str(path)],input=pcm,check=True)
    if container=='flac':
     bad=bytearray(path.read_bytes());bad[len(bad)//2]^=128;corrupt=Path(folder)/'corrupt.flac';corrupt.write_bytes(bad)
     with self.assertRaises((ValueError,RuntimeError)):
      with FlacRF(corrupt,0,262144,bank_samples=16384) as reader:
       for _ in range(16):reader.read(20480)
    for capacity,count in ((8,262144),(64,32768)):
     with FlacRF(path,0,count,bank_samples=16384,prefetch_banks=capacity) as reader:
      reader.prefill();self.assertGreaterEqual(reader.pending.qsize(),min(capacity,count//16384))
      got=b''.join(reader.read(20480) for _ in range(count//16384))
     self.assertEqual(got,pack_pcm16(pcm[:count*2]));self.assertIsNotNone(reader.process.poll())
    for start in (0,16,131088):
     with FlacRF(path,start,32768,bank_samples=16384) as reader:
      got=reader.read(20480)+reader.read(20480)
     self.assertEqual(got,pack_pcm16(pcm[start*2:(start+32768)*2]));self.assertIsNotNone(reader.process.poll())
    with self.assertRaises(ValueError):
     with FlacRF(path,262128,32,bank_samples=16) as reader:reader.read(20);reader.read(20)
    with self.assertRaises(RuntimeError):
     with FlacRF(path,0,262144,bank_samples=16384) as reader:
      reader.read(20480);raise RuntimeError('transport stopped')
    self.assertIsNotNone(reader.process.poll())
if __name__=='__main__':unittest.main()
