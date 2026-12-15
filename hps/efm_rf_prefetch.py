"""Bounded process-prefetched RF upload, adapted from the analog test feeder."""
import ctypes,multiprocessing,queue,os,time
from hps.rf_stream_dma import StreamDMA
from hps.rf_extent import validate_samples
class Prepared:
 def __len__(self):return self.length
class PreparedDMA(StreamDMA):
 def write_lds(self,p):
  if not isinstance(p,Prepared) or not 0<len(p)<=2600000 or len(p)%20:raise ValueError('prepared RF')
  size=((len(p)+15)//16*16) if getattr(self,'packed',False) else len(p)//5*8
  if len(p.raw)!=size:raise ValueError('prepared RF format mismatch')
  if os.write(self.fd,p.raw)!=len(p.raw):raise RuntimeError('short prepared RF upload')
def fill(path,library,shared,free,ready,stop,samples,packed=False):
 os.sched_setscheduler(0,os.SCHED_OTHER,os.sched_param(0));os.sched_setaffinity(0,{1})
 lib=ctypes.CDLL(library);lib.rf_stream_unpack.argtypes=[ctypes.c_void_p,ctypes.c_size_t,ctypes.c_void_p,ctypes.c_size_t]
 try:
  with open(path,'rb') as f:
   for seq,start in enumerate(range(0,samples,2080000)):
    while not stop.is_set():
     try:slot=free.get(timeout=.1);break
     except queue.Empty:pass
    else:return
    n=min(2080000,samples-start);payload=f.read(n*5//4)
    if len(payload)!=n*5//4:raise RuntimeError('RF preparation length')
    if packed:
     padded=payload+bytes((-len(payload))%16)
     ctypes.memmove(ctypes.addressof(shared)+slot*4160000,padded,len(padded))
    elif lib.rf_stream_unpack(ctypes.c_char_p(payload),len(payload),ctypes.addressof(shared)+slot*4160000,4160000):raise RuntimeError('RF preparation')
    ready.put((seq,slot,n,start+n==samples))
 except BaseException as e:ready.put(('error',repr(e)))
def send_prepared(io,backend,path,library,samples,observe,network=None,trace=None,prep_trace=None):
 validate_samples(samples)
 packed=os.environ.get('ENDGAME_PACKED_RF','0')=='1'
 if packed:io.enable_packed()
 context=multiprocessing.get_context('spawn');shared=context.RawArray(ctypes.c_ubyte,16*4160000)
 free=context.Queue(16);ready=context.Queue(16);stop=context.Event()
 for slot in range(16):free.put(slot)
 from hps.efm_rf_network import network_fill
 worker=context.Process(target=network_fill if network else fill,args=(network if network else str(path),str(library),shared,free,ready,stop,samples)+((str(prep_trace) if prep_trace else None,packed) if network else (packed,)));worker.start()
 pending=[];total=0;sequence=0
 try:
  while len(pending)<min(16,(samples+2079999)//2080000):
   item=ready.get(timeout=65 if network else 15)
   if item[0]=='listening':print('LISTENING EFM RF on port 5821',flush=True);continue
   if item[0]=='error':raise RuntimeError(item[1])
   pending.append(item)
  while total<samples:
   row={'sequence':sequence,'start':time.monotonic(),'cpu_start':time.process_time()} if trace is not None else None
   try:
    item=pending.pop(0) if pending else ready.get(timeout=15)
    if row is not None:row['ready']=time.monotonic()
    if item[0]=='error':raise RuntimeError(item[1])
    seq,slot,n,last=item
    if seq!=sequence or not 0<=slot<16 or n!=min(2080000,samples-total) or bool(last)!=(total+n==samples):raise RuntimeError('prepared descriptor')
    p=Prepared();p.length=n*5//4;p.raw=memoryview(shared).cast('B')[slot*4160000:slot*4160000+(((p.length+15)//16*16) if packed else n*2)]
    first=39900000+total;bank=backend.acquire(seq,first,n,last)
    if row is not None:row['acquired']=time.monotonic()
    backend.seal(bank,seq,first,n,last,p)
    if row is not None:row['sealed']=time.monotonic()
    del p;free.put((slot,seq) if network else slot);total+=n;sequence+=1;observe(total)
   finally:
    if row is not None:
     row['end']=time.monotonic();row['cpu_end']=time.process_time();trace.append(row)
  backend.finish()
  if network:
   free.put(('done',sequence-1));item=ready.get(timeout=10)
   if item!=('network_done',):raise RuntimeError(str(item))
 finally:
  stop.set();worker.join(2)
  if worker.is_alive():worker.terminate();worker.join()
  free.close();ready.close()
