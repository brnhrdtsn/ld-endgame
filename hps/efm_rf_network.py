"""EGRS network receive into a fixed 16-slot prepared RF buffer."""
import socket,ctypes,os,queue,hashlib,time,json
from collections import deque

class BoundedTrace:
 def __init__(self,path):self.path=path;self.rows=deque(maxlen=2048)
 def write(self,row):self.rows.append(row)
 def close(self):
  with open(self.path,"w") as f:f.writelines(self.rows)

from host.rf_stream import HEADER,ACK,MAGIC
from host.rf_transfer import exact,TransferError

def receive_payload(connection,buffer,length,trace=None):
 view=memoryview(buffer).cast('B')
 if not 0<length<=len(view):raise ValueError('RF payload capacity')
 view=view[:length];offset=0
 while offset<length:
  begin=time.monotonic() if trace is not None else 0
  n=connection.recv_into(view[offset:])
  if trace is not None:
   duration=time.monotonic()-begin
   if duration>trace.get('recv_max_s',0):trace.update(recv_max_s=duration,recv_max_offset=offset,recv_max_bytes=n)
  if not n:raise TransferError('truncated RF payload')
  offset+=n
 return view

def validate_header(raw,sequence,total,samples):
 magic,seq,first,n,length,last,digest=HEADER.unpack(raw)
 if magic!=MAGIC or seq!=sequence or first!=39900000+total or last not in (0,1) or not 0<n<=2080000 or n%16 or (not last and n!=2080000) or length!=n*5//4 or total+n>samples or bool(last)!=(total+n==samples):raise ValueError('RF network descriptor')
 return n,length,bool(last),digest

def network_fill(address,library,shared,free,ready,stop,samples,trace_path=None,packed=False):
 os.sched_setscheduler(0,os.SCHED_OTHER,os.sched_param(0));os.sched_setaffinity(0,{1})
 lib=ctypes.CDLL(library);lib.rf_stream_unpack.argtypes=[ctypes.c_void_p,ctypes.c_size_t,ctypes.c_void_p,ctypes.c_size_t]
 trace=BoundedTrace(trace_path) if trace_path else None
 payload_buffer=(ctypes.c_ubyte*2600000)()
 try:
  with socket.socket() as server:
   server.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);server.bind((address[0],5821));server.listen(1);server.settimeout(60);ready.put(('listening',))
   c,peer=server.accept()
   with c:
    if peer[0]!=address[1]:raise ValueError('unexpected RF peer')
    c.settimeout(10);sequence=0;total=0
    while True:
     row={'sequence':sequence,'start':time.monotonic(),'cpu_start':time.process_time()} if trace else None
     while not stop.is_set():
      try:released=free.get(timeout=.1);break
      except queue.Empty:pass
     else:return
     if isinstance(released,tuple):
      slot,ackseq=released;c.sendall(ACK.pack(MAGIC,ackseq,1))
     else:slot=released
     if row is not None:row['free']=time.monotonic()
     n,length,last,digest=validate_header(exact(c,HEADER.size),sequence,total,samples)
     if row is not None:row['header']=time.monotonic()
     target=memoryview(shared).cast('B')[slot*4160000:(slot+1)*4160000] if packed else payload_buffer
     payload=receive_payload(c,target,length,row)
     if row is not None:
      row['received']=time.monotonic()
      row['tcp_info']=c.getsockopt(socket.IPPROTO_TCP,socket.TCP_INFO,256).hex()
     if hashlib.sha256(payload).digest()!=digest:raise ValueError('RF network digest')
     if row is not None:row['hashed']=time.monotonic()
     if packed:
      target[length:(length+15)//16*16]=bytes((-length)%16)
     elif lib.rf_stream_unpack(ctypes.addressof(payload_buffer),length,ctypes.addressof(shared)+slot*4160000,4160000):raise RuntimeError('RF network conversion')
     if row is not None:
      row['unpacked']=time.monotonic();row['cpu_end']=time.process_time();trace.write(json.dumps(row)+'\n')
     ready.put((sequence,slot,n,last));sequence+=1;total+=n
     if last:break
    # Initial unused slots can remain on short clips; they are not acknowledgements.
    acknowledged=0
    while not stop.is_set():
     try:released=free.get(timeout=.1)
     except queue.Empty:continue
     if not isinstance(released,tuple):continue
     if released[0]=='done':
      if acknowledged!=min(sequence,16):raise RuntimeError('terminal acknowledgement count')
      c.sendall(ACK.pack(MAGIC,released[1],2));ready.put(('network_done',));return
     c.sendall(ACK.pack(MAGIC,released[1],1));acknowledged+=1
 except BaseException as e:
  if trace:
   if 'row' in locals() and row is not None:trace.write(json.dumps(dict(row,error=repr(e),end=time.monotonic()))+'\n')
   trace.close()
  ready.put(('error',repr(e)))
 finally:
  if trace:trace.close()
