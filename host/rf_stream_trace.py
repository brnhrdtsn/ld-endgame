"""Opt-in compressed-source sender trace; raw LDS send path is not instrumented.
Set ENDGAME_RF_TRACE to the output JSON and use normal rf_stream_send arguments."""
import json, os, sys, time
from pathlib import Path
if __package__:
 from . import rf_stream_send as sender
 from .rf_stream import HEADER
else:
 sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
 from host import rf_stream_send as sender
 from host.rf_stream import HEADER
rows=[]
class Timed:
 def __init__(self,obj,kind):self.obj=obj;self.kind=kind;self.sequence=-1
 def __getattr__(self,name):return getattr(self.obj,name)
 def call(self,name,*args):
  start=time.perf_counter();ok=False;result=None
  try:
   result=getattr(self.obj,name)(*args)
   ok=True;return result
  finally:
   rows.append(dict(kind=self.kind,operation=name,sequence=self.sequence,start=start,seconds=time.perf_counter()-start,bytes=(len(args[0]) if name!='read' else args[0]),ok=ok))
 def read(self,n):self.sequence+=1;return self.call('read',n)
 def sendall(self,data):
  if len(data)==HEADER.size:self.sequence=HEADER.unpack(data)[1]
  return self.call('sendall',data)
 def recv_into(self,data):return self.call('recv_into',data)
def main():
 if any(arg in ('-h', '--help') for arg in sys.argv[1:]):
  sender.main()
  return
 trace_env = os.environ.get('ENDGAME_RF_TRACE')
 if not trace_env:
  raise SystemExit('ENDGAME_RF_TRACE environment variable must be set to an output JSON path.')
 rows.clear()
 path=Path(trace_env)
 original=sender.send_reader
 sender.send_reader=lambda c,s,*a,**kw:original(Timed(c,'socket'),Timed(s,'source'),*a,**kw)
 try:sender.main()
 finally:
  sender.send_reader=original
  path.write_text(json.dumps(rows,indent=2)+'\n')
if __name__=='__main__':main()
