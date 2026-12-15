"""Packed network path preserves bytes/digest and bypasses RF expansion."""
import ctypes,hashlib,queue,unittest,tempfile,json
from unittest.mock import Mock,patch
from host.rf_stream import HEADER,MAGIC,ACK
from hps.efm_rf_network import network_fill
class Connection:
 def __init__(self,raw):self.raw=raw;self.sent=[]
 def __enter__(self):return self
 def __exit__(self,*a):pass
 def settimeout(self,*a):pass
 def recv(self,n):v=self.raw[:n];self.raw=self.raw[n:];return v
 def recv_into(self,v):n=min(7,len(v),len(self.raw));v[:n]=self.raw[:n];self.raw=self.raw[n:];return n
 def getsockopt(self,*args):return bytes(range(256))
 def sendall(self,b):self.sent.append(b)
class PackedNetworkTests(unittest.TestCase):
 def run_case(self,bad=False,trace=False):
  data=bytes(range(20));digest=hashlib.sha256(data).digest() if not bad else bytes(32)
  c=Connection(HEADER.pack(MAGIC,0,39900000,16,20,1,digest)+data)
  server=Mock();server.__enter__=Mock(return_value=server);server.__exit__=Mock(return_value=False);server.accept.return_value=(c,('192.0.2.2',123))
  shared=(ctypes.c_ubyte*4160000)();shared[20:32]=[255]*12
  free=queue.Queue();ready=queue.Queue();stop=Mock();stop.is_set.return_value=False
  for v in (0,(0,0),('done',0)):free.put(v)
  lib=Mock()
  with tempfile.TemporaryDirectory() as directory,patch('socket.socket',return_value=server),patch('os.sched_setscheduler'),patch('os.sched_setaffinity'),patch('ctypes.CDLL',return_value=lib):
   path=directory+'/trace.json' if trace else None
   network_fill(('192.0.2.1','192.0.2.2'),'unused',shared,free,ready,stop,16,trace_path=path,packed=True)
   if trace:
    from pathlib import Path
    rows=[json.loads(line) for line in Path(path).read_text().splitlines()]
    self.assertEqual(rows[0]['tcp_info'],bytes(range(256)).hex())
    self.assertGreaterEqual(rows[0]['recv_max_s'],0)
    self.assertLessEqual(rows[0]['header'],rows[0]['received'])
  lib.rf_stream_unpack.assert_not_called()
  self.assertEqual(ready.get(timeout=1),('listening',))
  if bad:
   self.assertEqual(ready.get(timeout=1)[0],'error');self.assertEqual(c.sent,[])
  else:
   self.assertEqual(ready.get(timeout=1),(0,0,16,True));self.assertEqual(ready.get(timeout=1),('network_done',))
   self.assertEqual(bytes(shared[:32]),data+bytes(12))
   self.assertEqual(c.sent,[ACK.pack(MAGIC,0,1),ACK.pack(MAGIC,0,2)])
 def test_packed_receive(self):self.run_case()
 def test_packed_trace(self):self.run_case(trace=True)
 def test_hash_rejected(self):self.run_case(True)
if __name__=='__main__':unittest.main()
