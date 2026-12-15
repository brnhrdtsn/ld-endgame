"""Explicit shared DMA plus corrected PCM HDMI playback; preserves bridges."""
import argparse,hashlib,json,os,subprocess,time,fcntl,struct,ctypes
from pathlib import Path
from hps.rf_stream_dma import StreamDMA
from hps.rf_stream_backend import StreamBackend,prepare_epoch

class FixtureDMA(StreamDMA):
 """Preconvert this bounded repeated fixture once, outside real-time playback.
 No driver/DMA contract change. Two periods allow a contiguous wrap slice.
 """
 def prepare_fixture(self,payload):
  if not isinstance(payload,bytes) or not 0<len(payload)<=12500000 or len(payload)%20:raise ValueError('fixture extent')
  size=len(payload)//5*8;decoded=ctypes.create_string_buffer(size)
  if self.lib.rf_stream_unpack(ctypes.c_char_p(payload),len(payload),decoded,size):raise ValueError('fixture conversion')
  self.fixture_encoded=payload+payload;self.fixture_pcm=bytes(decoded.raw)*2
  self.fixture_period=len(payload);self.fixture_offset=0
 def write_lds(self,payload):
  n=len(payload);at=self.fixture_offset
  if not 0<n<=2600000 or n%20 or payload!=self.fixture_encoded[at:at+n]:raise ValueError('fixture sequence')
  start=at//5*8;size=n//5*8
  if os.write(self.fd,memoryview(self.fixture_pcm)[start:start+size])!=size:raise RuntimeError('short DMA upload')
  self.fixture_offset=(at+n)%self.fixture_period

def main():
 p=argparse.ArgumentParser();p.add_argument('--run',action='store_true',required=True);p.add_argument('--session',type=int,required=True);p.add_argument('--decode',type=int,choices=[0,1],required=True);p.add_argument('--repeats',type=int,default=1,choices=range(1,41));p.add_argument('--stall-ms',type=int,default=0,choices=[0,20]);p.add_argument('--recover-full',action='store_true');p.add_argument('--recover-source',action='store_true');p.add_argument('--mute',action='store_true');p.add_argument('--capture-first',action='store_true');a=p.parse_args()
 if a.decode!=1:raise ValueError('timed test requires analog decoding')
 root=Path.cwd();meta=json.loads((root/'repeat-fixture.json').read_text())
 for name,h in meta['files'].items():
  if hashlib.sha256((root/name).read_bytes()).hexdigest()!=h:raise ValueError('hash: '+name)
 payload=(root/'repeat.lds').read_bytes();base=meta['rf_samples'];assert 0<base<=10000000 and base%16==0
 if a.repeats!=meta.get('repeats',1):raise ValueError('reference repeat count mismatch')
 n=base*a.repeats
 os.sched_setaffinity(0,{0});tag=f'session-{a.session}';ready=root/(tag+'.ready')
 if ready.exists():raise RuntimeError('stale ready file; use a new session')
 child=None;result={'status':'FAILED','session':a.session,'decode':a.decode,'repeats':a.repeats,'stall_ms':a.stall_ms}
 with FixtureDMA('/dev/endgame-rf-dma',root/'librf_stream.so') as io:
  try:
   io.prepare_fixture(payload)
   fd=os.open('/dev/endgame-analog-dma',os.O_RDWR|os.O_CLOEXEC)
   try:
    b=bytearray(32);fcntl.ioctl(fd,0x80204143,b,True);old=struct.unpack('<6IQ',b)
    recover_source=a.recover_source and old[0]==220 and old[1]==0 and old[2]&0x1c==4 and 0<=old[3]-old[4]<=64
    recover=recover_source or a.recover_full and old[0]==28 and old[1]==0 and not old[2]&0x1c and old[3]>=old[4] and old[3]-old[4]==64
    if not old[0]&4 or (old[0]&264 and not recover) or old[1]&2 or a.session<=old[6]:raise RuntimeError('prior analog session not quiesced/newer')
   finally:os.close(fd)
   result['restart']=prepare_epoch(io);time.sleep(.005)
   backend=StreamBackend(io,39900000,timeout=5)
   with open(tag+'.consumer.log','w') as log:
    child=subprocess.Popen([str(root/'analog-timed-audio-play'),'coeff.bin','repeat.common','repeat.pcm',str(a.session),str(a.session),str(ready),str(a.repeats),str(a.stall_ms),'coeff.txt']+(['recover-full'] if a.recover_full else [])+(['capture-first'] if a.capture_first else [])+(['recover-source'] if a.recover_source else [])+(['muted'] if a.mute else []),stdout=log,stderr=subprocess.STDOUT)
    deadline=time.monotonic()+10
    while not ready.exists():
     if child.poll() is not None or time.monotonic()>deadline:raise RuntimeError('consumer not ready')
     time.sleep(.001)
    seq=0
    for offset in range(0,n,2080000):
     count=min(2080000,n-offset);last=offset+count==n;first=39900000+offset
     start=(offset%base)//4*5;size=count//4*5;chunk=payload[start:start+size]
     if len(chunk)<size:chunk+=payload[:size-len(chunk)]
     bank=backend.acquire(seq,first,count,last);backend.seal(bank,seq,first,count,last,chunk);seq+=1
    backend.finish();rc=child.wait(timeout=10)
    if rc:raise RuntimeError('consumer failed')
   result.update(status='PASS',replay_status=io.read32(4),metrics=backend.metrics,consumer=json.loads((root/(tag+'.consumer.log')).read_text()))
  except Exception as e:
   result['error']=repr(e)
   # Stop RF via the existing abort/drain contract; never reset bridges.
   if 'backend' in locals():backend.abort()
   if child is not None:
    try:child.wait(timeout=11)
    except subprocess.TimeoutExpired:raise RuntimeError('consumer stuck; preserve board state')
   raise
  finally:
   if 'backend' in locals():result['metrics']=backend.metrics
   result['muted']=a.mute
   (root/(tag+'.json')).write_text(json.dumps(result,indent=2)+'\n');print(json.dumps(result),flush=True)
if __name__=='__main__':main()
