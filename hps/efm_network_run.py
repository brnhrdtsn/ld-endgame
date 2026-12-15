"""Explicit PC Ethernet -> FPGA EFM -> HPS PCM -> HDMI playback, bounded exact extents up to two hours."""
import argparse,ipaddress,json,os,subprocess,time,hashlib
from pathlib import Path
from collections import deque
from hps.efm_rf_prefetch import PreparedDMA,send_prepared
from hps.rf_stream_backend import StreamBackend,prepare_epoch
from hps.efm_consumer_result import parse_consumer_result
from hps.rf_extent import playback_samples,RF_RATE

def main():
 p=argparse.ArgumentParser();p.add_argument('--run',action='store_true',required=True);p.add_argument('--session',type=int,required=True);extent=p.add_mutually_exclusive_group(required=True);extent.add_argument('--seconds',type=int);extent.add_argument('--samples',type=int);p.add_argument('--bind',type=ipaddress.IPv4Address,required=True);p.add_argument('--peer',type=ipaddress.IPv4Address,required=True);p.add_argument('--capture',action='store_true');p.add_argument('--transport-only',action='store_true');p.add_argument('--packed-rf',action='store_true');p.add_argument('--trace',action='store_true',help='Keep last2048 upload timings and bounded receive trace');a=p.parse_args()
 samples=playback_samples(a.seconds,a.samples);seconds=samples/RF_RATE
 if a.packed_rf:os.environ['ENDGAME_PACKED_RF']='1'
 if (a.capture and a.transport_only) or a.session<=0 or (a.capture and seconds>3):raise ValueError('bounded session/duration')
 trace=deque(maxlen=2048) if a.trace else None
 r=Path.cwd();tag=f'network-{a.session}';ready=r/(tag+'.ready')
 if ready.exists():raise RuntimeError('use a fresh session')
 result=dict(status='FAILED',session=a.session,seconds=seconds,samples=samples,source='PC Ethernet',capture=a.capture,transport_only=a.transport_only);child=None;backend=None
 os.sched_setaffinity(0,{0});os.sched_setscheduler(0,os.SCHED_RR,os.sched_param(5))
 with PreparedDMA('/dev/endgame-rf-dma',r/'librf_stream.so') as io:
  try:
   result['restart']=prepare_epoch(io);time.sleep(.005);backend=StreamBackend(io,39900000,timeout=5)
   binary='efm-network-drain' if a.transport_only else 'efm-audio-first-live' if a.capture else 'efm-audio-first-stream'
   with open(tag+'.consumer.log','w') as log:
    child=subprocess.Popen([str(r/binary),str(a.session),str(a.session),'39900000',str(ready),tag+'.records',tag+'.timing'],env=dict(os.environ,LD_LIBRARY_PATH=str(r/'lib'),ENDGAME_RF_SAMPLES=str(samples)),stdout=log,stderr=subprocess.STDOUT,preexec_fn=lambda:os.sched_setscheduler(0,os.SCHED_OTHER,os.sched_param(0)))
    deadline=time.monotonic()+10
    while not ready.exists():
     if child.poll() is not None or time.monotonic()>deadline:raise RuntimeError('consumer not ready')
     time.sleep(.001)
    next_progress=0.0
    def observe(uploaded):
     nonlocal next_progress
     now=time.monotonic()
     if now>=next_progress:
      progress=dict(session=a.session,monotonic=now,uploaded_samples=uploaded,total_samples=samples,replay_status=io.read32(4),metrics=backend.metrics)
      temporary=r/(tag+'.progress.tmp');temporary.write_text(json.dumps(progress)+'\n');os.replace(temporary,r/(tag+'.progress.json'));next_progress=now+5
     if child.poll() is not None:raise RuntimeError('consumer stopped during network playback')
    send_prepared(io,backend,None,r/'librf_stream.so',samples,observe,network=(str(a.bind),str(a.peer)),trace=trace,prep_trace=r/(tag+'.receive.jsonl') if a.trace else None)
    if child.wait(timeout=10):raise RuntimeError('digital audio consumer failed')
   consumer=parse_consumer_result((r/(tag+'.consumer.log')).read_text())
   if not a.transport_only and (not consumer['pcm_before_eof'] or consumer['pcm_frames']<1):raise RuntimeError('no concurrent PCM')
   if a.capture:
    expected=json.loads((r/'audio-first-manifest.json').read_text())['expected'];hashes={k:hashlib.sha256((r/(tag+'.records.'+k)).read_bytes()).hexdigest() for k in ('pcm','quality')}
    if hashes!=expected:raise RuntimeError('network PCM mismatch')
    reference=json.loads((r/'fixture.json').read_text())
    h=hashlib.sha256()
    with (r/(tag+'.records')).open('rb') as f:
     for b in iter(lambda:f.read(1048576),b''):h.update(b)
    if h.hexdigest()!=reference['files']['short.expected']:raise RuntimeError('network EFM mismatch')
    result['exact_pcm_quality']=hashes;result['exact_efm_sha256']=h.hexdigest()
   result.update(status='PASS',consumer=consumer,metrics=backend.metrics,replay_status=io.read32(4))
  except BaseException as e:
   result['error']=repr(e)
   try:result['replay_status_before_abort']=io.read32(4)
   except Exception as status_error:result['status_read_error']=repr(status_error)
   if backend is not None:backend.abort()
   raise
  finally:
   if backend is not None:result['metrics']=backend.metrics
   if trace is not None:(r/(tag+'.upload.json')).write_text(json.dumps(list(trace))+'\n')
   if child is not None and child.poll() is None:
    child.terminate()
    try:child.wait(timeout=2)
    except subprocess.TimeoutExpired:child.kill();child.wait()
   (r/(tag+'.json')).write_text(json.dumps(result,indent=2)+'\n');print(json.dumps(result),flush=True)
if __name__=='__main__':main()
