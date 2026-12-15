import io,json,tempfile,unittest
from pathlib import Path
from host.rf_send_trace import SendTrace
from host.rf_stream import send_reader,ACK,MAGIC
class TraceTests(unittest.TestCase):
 def test_transfer_and_failure(self):
  class Socket:
   def __init__(self,fail):self.data=bytearray(ACK.pack(MAGIC,0,1)+ACK.pack(MAGIC,0,2));self.sent=[];self.fail=fail
   def sendall(self,b):self.sent.append(b)
   def recv_into(self,b):
    data=self.recv(len(b));b[:len(data)]=data;return len(data)
   def recv(self,n):
    if self.fail:return b''
    b=bytes(self.data[:n]);del self.data[:n];return b
  for fail in (False,True):
   with tempfile.TemporaryDirectory() as d:
    t=SendTrace(Path(d)/'trace.json');s=Socket(fail)
    if fail:
     with self.assertRaises(Exception):send_reader(s,io.BytesIO(bytes(20)),0,16,trace=t)
    else:self.assertTrue(send_reader(s,io.BytesIO(bytes(20)),0,16,trace=t)['playback_completed'])
    t.close();events=json.loads(t.path.read_text())['events']
    self.assertEqual([v['operation'] for v in events[:5]],['read','hash_header','send_header','send_payload','ack'])
    self.assertEqual(events[-1]['ok'],not fail)
    self.assertTrue(all(v['end']>=v['start'] and v['sequence']==0 for v in events))
 def test_bounded(self):
  with tempfile.TemporaryDirectory() as d:
   t=SendTrace(Path(d)/'trace.json',3)
   for i in range(10):t.call('test',i,lambda:None)
   t.close();self.assertEqual([x['sequence'] for x in json.loads(t.path.read_text())['events']],[7,8,9])
