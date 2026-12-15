import unittest,ctypes,hashlib
from hps.efm_rf_network import validate_header,receive_payload
from host.rf_stream import HEADER,MAGIC
class HeaderTests(unittest.TestCase):
 def test_valid(self):
  for seq,n,total,size,last in [(0,2080000,0,4160000,0),(1,2080000,2080000,4160000,1),(0,16,0,16,1)]:
   self.assertEqual(validate_header(HEADER.pack(MAGIC,seq,39900000+total,n,n*5//4,last,b'x'*32),seq,total,size)[:3],(n,n*5//4,bool(last)))
 def test_reject(self):
  good=[MAGIC,0,39900000,2080000,2600000,0,b'x'*32]
  for i,v in [(0,b'BADMAGIC'),(1,1),(2,39900016),(3,0),(3,17),(4,1),(5,1),(5,2)]:
   fields=good.copy();fields[i]=v
   with self.assertRaises(ValueError):validate_header(HEADER.pack(*fields),0,0,4160000)
class PayloadTests(unittest.TestCase):
 def test_partial_and_reused_buffer(self):
  class Connection:
   def __init__(self,data):self.data=data
   def recv_into(self,view):
    n=min(17,len(view),len(self.data));view[:n]=self.data[:n];self.data=self.data[n:];return n
  buffer=(ctypes.c_ubyte*1024)()
  for n in (1024,20,511,1):
   data=bytes((i*73+n)%256 for i in range(n));result=receive_payload(Connection(data),buffer,n)
   self.assertEqual(bytes(result),data);self.assertEqual(hashlib.sha256(result).digest(),hashlib.sha256(data).digest())
   self.assertEqual(result.obj,buffer)
  with self.assertRaises(ValueError):receive_payload(Connection(b''),buffer,1025)
  with self.assertRaises(ValueError):receive_payload(Connection(b''),buffer,0)
  with self.assertRaises(ValueError):receive_payload(Connection(b'abc'),buffer,4)
if __name__=='__main__':unittest.main()
