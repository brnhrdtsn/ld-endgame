"""Bounded analog reference playback through the proven PC RF feeder."""
import argparse,ipaddress,json,os,subprocess,time,hashlib
from pathlib import Path
from hps.efm_rf_prefetch import PreparedDMA,send_prepared
from hps.rf_stream_backend import StreamBackend,prepare_epoch

def main():
 p=argparse.ArgumentParser();p.add_argument('--run',action='store_true',required=True);p.add_argument('--session',type=int,required=True);p.add_argument('--seconds',type=int,required=True);p.add_argument('--bind',type=ipaddress.IPv4Address,required=True);p.add_argument('--peer',type=ipaddress.IPv4Address,required=True);p.add_argument('--recover-source',action='store_true');p.add_argument('--recover-full',action='store_true');m=p.add_mutually_exclusive_group();m.add_argument('--transport-only',action='store_true');m.add_argument('--decode-only',action='store_true');p.add_argument('--packed-rf',action='store_true');a=p.parse_args()
 if a.packed_rf:os.environ['ENDGAME_PACKED_RF']='1'
 if a.session<=0 or not 1<=a.seconds<=60 or (a.recover_source and a.recover_full):raise ValueError('bounded session/duration')
 r=Path.cwd();tag=f'selected-{a.session}';ready=r/(tag+'.ready')
 if ready.exists():raise RuntimeError('use a fresh session')
 meta=json.loads((r/'continuous.json').read_text())
 if a.seconds*40000000!=meta['samples']:raise ValueError('reference extent')
 for n,h in meta['files'].items():
  if hashlib.sha256((r/n).read_bytes()).hexdigest()!=h:raise ValueError('reference hash '+n)
 expected_status='TRANSPORT_PASS' if a.transport_only else 'DECODE_PASS' if a.decode_only else 'PASS'
 child_env=dict(os.environ)
 for key in ('ENDGAME_ANALOG_TRANSPORT_ONLY','ENDGAME_ANALOG_DECODE_ONLY'):child_env.pop(key,None)
 result=dict(status='FAILED',transport_only=a.transport_only,decode_only=a.decode_only,session=a.session,seconds=a.seconds,source='PC Ethernet');child=None;backend=None;trace=[]
 os.sched_setaffinity(0,{0});os.sched_setscheduler(0,os.SCHED_RR,os.sched_param(5))
 with PreparedDMA('/dev/endgame-rf-dma',r/'librf_stream.so') as io:
  try:
   result['restart']=prepare_epoch(io);time.sleep(.005);backend=StreamBackend(io,39900000,timeout=5)
   with open(tag+'.consumer.log','w') as log:
    child=subprocess.Popen([str(r/'analog-timed-audio-play'),'coeff.bin','concert.common','concert.pcm',str(a.session),str(a.session),str(ready),'1','0','coeff.txt','continuous','audio-first-44100']+(['recover-source'] if a.recover_source else [])+(['recover-full'] if a.recover_full else []),env=dict(child_env,**({'ENDGAME_ANALOG_TRANSPORT_ONLY':'1'} if a.transport_only else {'ENDGAME_ANALOG_DECODE_ONLY':'1'} if a.decode_only else {}),LD_LIBRARY_PATH=str(r/'lib'),ENDGAME_TRANSFER_PROFILE=str(r/(tag+'.io.json'))),stdout=log,stderr=subprocess.STDOUT,preexec_fn=lambda:os.sched_setscheduler(0,os.SCHED_OTHER,os.sched_param(0)))
    deadline=time.monotonic()+10
    while not ready.exists():
     if child.poll() is not None or time.monotonic()>deadline:raise RuntimeError('consumer not ready')
     time.sleep(.001)
    def observe(_):
     if child.poll() is not None:raise RuntimeError('consumer stopped during network playback')
    send_prepared(io,backend,None,r/'librf_stream.so',a.seconds*40000000,observe,network=(str(a.bind),str(a.peer)),trace=trace,prep_trace=r/(tag+'.prep.jsonl'))
    if child.wait(timeout=10):raise RuntimeError('analog audio consumer failed')
   consumer=json.loads((r/(tag+'.consumer.log')).read_text())
   if consumer['status']!=expected_status or (not a.transport_only and consumer['corrected_frames']<1):raise RuntimeError('no concurrent PCM')
   result.update(status=expected_status,consumer=consumer,metrics=backend.metrics,replay_status=io.read32(4))
  except BaseException as e:
   result['error']=repr(e)
   if backend is not None:backend.abort()
   raise
  finally:
   if backend is not None:result['metrics']=backend.metrics
   (r/(tag+'.trace.json')).write_text(json.dumps(trace,indent=2)+'\n')
   if child is not None and child.poll() is None:
    child.terminate()
    try:child.wait(timeout=2)
    except subprocess.TimeoutExpired:child.kill();child.wait()
   (r/(tag+'.json')).write_text(json.dumps(result,indent=2)+'\n');print(json.dumps(result),flush=True)
if __name__=='__main__':main()
