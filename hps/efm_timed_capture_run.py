"""Explicit bounded real-RF ESH1 capture; explicit optional audio-first PCM return; no bridge reset."""
import argparse,hashlib,json,os,subprocess,time
from pathlib import Path
from hps.efm_rf_prefetch import PreparedDMA,send_prepared
from hps.rf_stream_backend import StreamBackend,prepare_epoch

def file_sha(path):
 h=hashlib.sha256()
 with path.open('rb') as f:
  for block in iter(lambda:f.read(1048576),b''):h.update(block)
 return h.hexdigest()

def main():
 p=argparse.ArgumentParser();p.add_argument('--run',action='store_true',required=True);p.add_argument('--session',type=int,required=True);p.add_argument('--live-pcm',action='store_true');p.add_argument('--audio-first',action='store_true');p.add_argument('--probe-return',action='store_true');p.add_argument('--probe-binary',choices=['efm-return-probe','efm-return-probe-low-latency'],default='efm-return-probe');a=p.parse_args()
 if sum((a.live_pcm,a.probe_return,a.audio_first))>1:raise ValueError('select one consumer')
 if a.session<=0:raise ValueError('session')
 root=Path.cwd();meta=json.loads((root/'fixture.json').read_text())
 for name in ('short.lds','short.expected'):
  if file_sha(root/name)!=meta['files'][name]:raise ValueError('fixture hash '+name)
 n=meta['rf_samples'];origin=meta['origin'];assert 0<n<=120000000 and n%16==0 and origin==39900000
 assert (root/'short.lds').stat().st_size==n*5//4
 tag=f'efm-{a.session}';ready=root/(tag+'.ready')
 if ready.exists():raise RuntimeError('use a new session')
 result={'status':'FAILED','session':a.session};child=None;backend=None;decoder=None;decoder_log=None;live_seen=False;fifo=None
 os.sched_setaffinity(0,{0});os.sched_setscheduler(0,os.SCHED_RR,os.sched_param(5))
 with PreparedDMA('/dev/endgame-rf-dma',root/'librf_stream.so') as io:
  try:
   result['restart']=prepare_epoch(io);time.sleep(.005);backend=StreamBackend(io,origin,timeout=5)
   if a.live_pcm:
    fifo=root/(tag+'.fifo');os.mkfifo(fifo)
    decoder_log=open(tag+'.decoder.log','w')
    decoder=subprocess.Popen(['taskset','-c','2',str(root/'efm-incremental-arm64'),str(fifo),tag+'.pcm',tag+'.quality',tag+'.meta','4096','0'],env=dict(os.environ,LD_LIBRARY_PATH=str(root/'lib')),stdout=decoder_log,stderr=subprocess.STDOUT)
   with open(tag+'.consumer.log','w') as log:
    child=subprocess.Popen([str(root/('efm-audio-first-live' if a.audio_first else a.probe_binary if a.probe_return else 'efm-timed-capture')),str(a.session),str(a.session),str(origin),str(ready),str(fifo) if fifo else tag+'.records',tag+'.timing']+([tag+'.records'] if fifo else []),env=dict(os.environ,LD_LIBRARY_PATH=str(root/'lib')),stdout=log,stderr=subprocess.STDOUT,preexec_fn=lambda:os.sched_setscheduler(0,os.SCHED_OTHER,os.sched_param(0)))
    deadline=time.monotonic()+10
    while not ready.exists():
     if child.poll() is not None or time.monotonic()>deadline:raise RuntimeError('capture not ready')
     time.sleep(.001)
    def observe(uploaded):
     nonlocal live_seen
     if child.poll() is not None:raise RuntimeError('capture stopped during RF upload')
     suffix='.records.pcm' if a.audio_first else '.pcm'
     if (a.live_pcm or a.audio_first) and (root/(tag+suffix)).exists() and (root/(tag+suffix)).stat().st_size>0 and uploaded<n:live_seen=True
    send_prepared(io,backend,root/'short.lds',root/'librf_stream.so',n,observe)
    if child.wait(timeout=32):raise RuntimeError('capture failed')
   if decoder is not None:
    if decoder.wait(timeout=10):raise RuntimeError('live PCM decoder failed')
    manifest=json.loads((root/'pcm-manifest.json').read_text())
    hashes={k:hashlib.sha256((root/(tag+'.'+k)).read_bytes()).hexdigest() for k in manifest['expected']}
    if hashes!=manifest['expected'] or not live_seen:raise RuntimeError('PCM mismatch or no PCM before final RF bank')
    result['live_pcm']=dict(frames=(root/(tag+'.pcm')).stat().st_size//4,sha256=hashes,pcm_before_final_bank=live_seen)
   if a.audio_first:
    consumer=json.loads((root/(tag+'.consumer.log')).read_text())
    expected_pcm=json.loads((root/'audio-first-manifest.json').read_text())
    hashes={k:hashlib.sha256((root/(tag+'.records.'+k)).read_bytes()).hexdigest() for k in ('pcm','quality')}
    if hashes!=expected_pcm['expected'] or not consumer['pcm_before_eof'] or not live_seen:raise RuntimeError('audio-first PCM mismatch or not concurrent')
    result['audio_first']=dict(frames=consumer['pcm_frames'],sha256=hashes,pcm_before_eof=True,pcm_before_final_rf_bank=live_seen)
   got_size=(root/(tag+'.records')).stat().st_size;got_sha=file_sha(root/(tag+'.records'))
   if got_sha!=meta['files']['short.expected']:raise RuntimeError('EFM hash mismatch')
   result.update(status='PASS_EXACT_EFM',rf_samples=n,records=got_size//16,records_sha256=got_sha,replay_status=io.read32(4),metrics=backend.metrics,consumer=json.loads((root/(tag+'.consumer.log')).read_text()))
  except Exception as e:
   result['error']=repr(e)
   if backend is not None:backend.abort()
   if child is not None:
    try:child.wait(timeout=35)
    except subprocess.TimeoutExpired:
     child.terminate()
     try:child.wait(timeout=2)
     except subprocess.TimeoutExpired:child.kill();child.wait()
   raise
  finally:
   if decoder is not None and decoder.poll() is None:
    decoder.terminate()
    try:decoder.wait(timeout=2)
    except subprocess.TimeoutExpired:decoder.kill();decoder.wait()
   if decoder_log is not None:decoder_log.close()
   if fifo is not None:fifo.unlink(missing_ok=True)
   (root/(tag+'.json')).write_text(json.dumps(result,indent=2)+'\n');print(json.dumps(result),flush=True)
if __name__=='__main__':main()
