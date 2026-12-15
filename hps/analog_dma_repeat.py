"""Explicit repeated-session DMA test; preserves pinned buffers and bridge state."""
import argparse,hashlib,json,os,subprocess,time,fcntl,struct
from pathlib import Path
from hps.rf_stream_dma import StreamDMA
from hps.rf_stream_backend import StreamBackend,prepare_epoch

def main():
 p=argparse.ArgumentParser();p.add_argument('--run',action='store_true',required=True);p.add_argument('--session',type=int,required=True);p.add_argument('--decode',type=int,choices=[0,1],required=True);p.add_argument('--repeats',type=int,default=1,choices=range(1,41));p.add_argument('--stall-ms',type=int,default=0,choices=[0,20]);p.add_argument('--tbc-dir');p.add_argument('--buffered',action='store_true');p.add_argument('--recover-full',action='store_true');a=p.parse_args()
 if (a.buffered or a.recover_full) and not a.tbc_dir:raise ValueError('explicit TBC fixture required for test modes')
 root=Path.cwd();meta=json.loads((root/'repeat-fixture.json').read_text())
 for name,h in meta['files'].items():
  if hashlib.sha256((root/name).read_bytes()).hexdigest()!=h:raise ValueError('hash: '+name)
 if a.tbc_dir:
  tbc=Path(a.tbc_dir);tm=json.loads((tbc/'fixture.json').read_text())
  for name in ('coeff.txt','expected.bin'):
   if hashlib.sha256((tbc/name).read_bytes()).hexdigest()!=tm['files'][name]:raise ValueError('TBC hash: '+name)
 payload=(root/'repeat.lds').read_bytes();base=meta['rf_samples'];assert 0<base<=10000000 and base%16==0
 if a.repeats!=meta.get('repeats',1):raise ValueError('reference repeat count mismatch')
 n=base*a.repeats
 os.sched_setaffinity(0,{0});tag=f'session-{a.session}';ready=root/(tag+'.ready')
 if ready.exists():raise RuntimeError('stale ready file; use a new session')
 child=None;result={'status':'FAILED','session':a.session,'decode':a.decode,'repeats':a.repeats,'stall_ms':a.stall_ms}
 with StreamDMA('/dev/endgame-rf-dma',root/'librf_stream.so') as io:
  try:
   fd=os.open('/dev/endgame-analog-dma',os.O_RDWR|os.O_CLOEXEC)
   try:
    b=bytearray(32);fcntl.ioctl(fd,0x80204143,b,True);old=struct.unpack('<6IQ',b)
    recover=a.recover_full and old[0]==28 and old[1]==0 and old[2]==0 and old[3]>=old[4] and old[3]-old[4]==64
    if not old[0]&4 or (old[0]&264 and not recover) or old[1]&2 or a.session<=old[6]:raise RuntimeError('prior analog session not quiesced/newer')
   finally:os.close(fd)
   result['restart']=prepare_epoch(io);time.sleep(.005)
   backend=StreamBackend(io,39900000,timeout=5)
   with open(tag+'.consumer.log','w') as log:
    child=subprocess.Popen([str(root/'analog-dma-consumer'),'coeff.bin','repeat.common','repeat.pcm',str(a.session),str(a.session),str(ready),str(a.decode),str(a.repeats),str(a.stall_ms)]+([a.tbc_dir,'recover-full' if a.recover_full else 'normal','buffered' if a.buffered else 'direct'] if a.tbc_dir else []),stdout=log,stderr=subprocess.STDOUT)
    deadline=time.monotonic()+5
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
   (root/(tag+'.json')).write_text(json.dumps(result,indent=2)+'\n');print(json.dumps(result),flush=True)
if __name__=='__main__':main()
