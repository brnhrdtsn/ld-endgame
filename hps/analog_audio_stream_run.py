"""One bounded continuous concert replay with actual HPS decode and HDMI return."""
import argparse,ctypes,fcntl,hashlib,json,os,socket,struct,subprocess,time,threading,contextlib,multiprocessing,queue
from pathlib import Path
from host.rf_stream_buffered import receive
from host.rf_stream import send
from hps.rf_stream_dma import StreamDMA
from hps.rf_stream_backend import StreamBackend,prepare_epoch
class Prepared:
 def __init__(self,payload,lib):
  self.length=len(payload);self.raw=ctypes.create_string_buffer(self.length//5*8)
  if lib.rf_stream_unpack(ctypes.c_char_p(payload),self.length,self.raw,len(self.raw)):raise ValueError('conversion')
 def __len__(self):return self.length
class PreparedDMA(StreamDMA):
 def write_lds(self,p):
  if self.child.poll() is not None:raise RuntimeError('audio consumer stopped')
  if not isinstance(p,Prepared) or not 0<len(p)<=2600000 or len(p)%20:raise ValueError('prepared input')
  if os.write(self.fd,memoryview(p.raw).cast('B'))!=len(p.raw):raise RuntimeError('short DMA upload')
@contextlib.contextmanager
def input_connection(a,meta):
 if a.local_rf:
  path=Path(a.local_rf)
  if path.stat().st_size!=500000000:raise ValueError('local RF size')
  h=hashlib.sha256()
  with path.open('rb') as f:
   for block in iter(lambda:f.read(1048576),b''):h.update(block)
  if h.hexdigest()!=meta['source_extent_sha256']:raise ValueError('local RF hash')
  yield None
 else:
  with socket.socket() as server:
   server.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);server.bind((a.bind,5821));server.listen(1);server.settimeout(120)
   print('LISTENING continuous 400000000 samples',flush=True)
   connection,peer=server.accept()
   with connection:
    if peer[0]!=a.peer:raise ValueError('unexpected peer')
    connection.settimeout(15);yield connection

def local_fill(path,library,shared,free,ready,stop):
 os.sched_setscheduler(0,os.SCHED_OTHER,os.sched_param(0));os.sched_setaffinity(0,{0})
 lib=ctypes.CDLL(library);lib.rf_stream_unpack.argtypes=[ctypes.c_void_p,ctypes.c_size_t,ctypes.c_void_p,ctypes.c_size_t]
 try:
  with open(path,'rb') as f:
   for seq,offset in enumerate(range(0,400000000,2080000)):
    while not stop.is_set():
     try:slot=free.get(timeout=.1);break
     except queue.Empty:pass
    else:return
    n=min(2080000,400000000-offset);payload=f.read(n//4*5)
    if len(payload)!=n//4*5 or lib.rf_stream_unpack(ctypes.c_char_p(payload),len(payload),ctypes.addressof(shared)+slot*4160000,4160000):raise ValueError('local conversion')
    ready.put((seq,slot,n,offset+n==400000000))
 except BaseException as e:ready.put(('error',repr(e)))
def receive_local(io,backend,path,library):
 context=multiprocessing.get_context('spawn');shared=context.RawArray(ctypes.c_ubyte,16*4160000)
 free=context.Queue(16);ready=context.Queue(16);stop=context.Event()
 for slot in range(16):free.put(slot)
 worker=context.Process(target=local_fill,args=(path,str(library),shared,free,ready,stop));worker.start()
 pending=[];total=0;count=0
 try:
  # Prepare sixteen physical DMA-sized slots before starting the RF clock.
  for _ in range(16):
   item=ready.get(timeout=15)
   if item[0]=='error':raise RuntimeError(item[1])
   pending.append(item)
  while True:
   item=pending.pop(0) if pending else ready.get(timeout=15)
   if item[0]=='error':raise RuntimeError(item[1])
   seq,slot,n,last=item
   if seq!=count:raise ValueError('local slot sequence')
   p=Prepared.__new__(Prepared);p.length=n//4*5;p.raw=memoryview(shared).cast('B')[slot*4160000:slot*4160000+n*2]
   first=39900000+total;bank=backend.acquire(seq,first,n,last);backend.seal(bank,seq,first,n,last,p)
   del p;free.put(slot);total+=n;count+=1
   if last:backend.finish();return dict(samples=total,chunks=count,playback_completed=True,source='verified RAM file',prefetch_process=True)
 finally:
  stop.set();worker.join(2)
  if worker.is_alive():worker.terminate();worker.join()
  free.close();ready.close()

def main():
 p=argparse.ArgumentParser();p.add_argument('--run',action='store_true',required=True);p.add_argument('--session',type=int,required=True);p.add_argument('--peer',required=True);p.add_argument('--bind',required=True);p.add_argument('--local-rf');p.add_argument('--discard-stopped',action='store_true');p.add_argument('--recover-source',action='store_true');p.add_argument('--mute',action='store_true');a=p.parse_args()
 root=Path.cwd();meta=json.loads((root/'continuous.json').read_text())
 for n,h in meta['files'].items():
  if hashlib.sha256((root/n).read_bytes()).hexdigest()!=h:raise ValueError('hash '+n)
 if meta['samples']!=400000000:raise ValueError('extent')
 os.sched_setaffinity(0,{0});os.sched_setscheduler(0,os.SCHED_RR,os.sched_param(5));tag=f'continuous-{a.session}';ready=root/(tag+'.ready')
 if ready.exists():raise ValueError('use new session')
 child=None;backend=None;result=dict(status='FAILED',session=a.session,muted=a.mute,local_rf=a.local_rf)
 with PreparedDMA('/dev/endgame-rf-dma',root/'librf_stream.so') as io:
  try:
   fd=os.open('/dev/endgame-analog-dma',os.O_RDWR)
   try:
    b=bytearray(32);fcntl.ioctl(fd,0x80204143,b,True);old=struct.unpack('<6IQ',b)
    discard=a.discard_stopped and old[0]==4 and old[1]==0 and not old[2]&0x1c and 0<=old[3]-old[4]<=64
    recover=discard or a.recover_source and old[0]==220 and old[1]==0 and old[2]&0x1c==4 and 0<=old[3]-old[4]<=64
    if (not recover and (old[0]!=4 or old[1]!=0 or old[2]&0x1c or old[3]!=old[4])) or a.session<=old[6]:raise RuntimeError('prior DMA not cleanly idle')
   finally:os.close(fd)
   result['restart']=prepare_epoch(io)
   with input_connection(a,meta) as connection:
    with open(tag+'.consumer.log','w') as log:
     child=subprocess.Popen([str(root/'analog-timed-audio-play'),'coeff.bin','concert.common','concert.pcm',str(a.session),str(a.session),str(ready),'1','0','coeff.txt','continuous']+(['muted'] if a.mute else [])+(['recover-source'] if a.recover_source else []),stdout=log,stderr=subprocess.STDOUT,preexec_fn=lambda:os.sched_setscheduler(0,os.SCHED_OTHER,os.sched_param(0)))
     io.child=child
     deadline=time.monotonic()+10
     while not ready.exists():
      if child.poll() is not None or time.monotonic()>deadline:raise RuntimeError('consumer startup')
      time.sleep(.001)
     backend=StreamBackend(io,39900000,timeout=5);prepared_samples=0
     def prepare(payload):
      nonlocal prepared_samples
      if not prepared_samples:
       os.sched_setscheduler(0,os.SCHED_OTHER,os.sched_param(0));os.sched_setaffinity(0,{1})
      prepared_samples+=len(payload)//5*4
      if prepared_samples>meta['samples']:raise ValueError('too many RF samples')
      return Prepared(payload,io.lib)
     if connection is None:
      result['stream']=receive_local(io,backend,a.local_rf,root/'librf_stream.so');prepared_samples=result['stream']['samples']
     else:result['stream']=receive(connection,backend,39900000,prefetch_chunks=16,prepare_payload=prepare,prefill=True)
     if prepared_samples!=meta['samples'] or child.wait(timeout=10):raise RuntimeError('incomplete decode')
    result['consumer']=json.loads((root/(tag+'.consumer.log')).read_text());result['status']='PASS'
  except BaseException as e:
   result['error']=repr(e)
   if backend:backend.abort()
   if child is not None:child.wait(timeout=15)
   raise
  finally:
   if backend:result['metrics']=backend.metrics
   (root/(tag+'.json')).write_text(json.dumps(result,indent=2)+'\n');print(json.dumps(result),flush=True)
if __name__=='__main__':main()
