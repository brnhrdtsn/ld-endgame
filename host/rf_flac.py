"""Bounded lossless FLAC RF -> packed 10-bit LDS reader; no extracted file."""
from pathlib import Path
from decimal import Decimal,InvalidOperation
import json,queue,shutil,subprocess,threading,os,time
import numpy as np
RF_RATE=40000000

def time_samples(value):
 try:
  fields=value.split(':')
  if not 1<=len(fields)<=3:raise ValueError('time syntax')
  seconds=Decimal(0)
  for i,field in enumerate(fields):
   v=Decimal(field)
   if not v.is_finite() or v<0 or (len(fields)>1 and i>0 and v>=60):raise ValueError('time component')
   if i<len(fields)-1 and v!=int(v):raise ValueError('fractional time component')
   seconds=seconds*60+v
  samples=seconds*RF_RATE
  if samples!=int(samples) or int(samples)%16:raise ValueError('time must align to 16 RF samples')
  return int(samples)
 except (InvalidOperation,OverflowError):raise ValueError('invalid time') from None

def pack_pcm16(raw):
 if not raw or len(raw)%8:raise ValueError('incomplete four-sample PCM group')
 x=np.frombuffer(raw,dtype='<u2')
 if np.any(x&63):raise ValueError('FLAC contains precision beyond 10 bits; refusing lossy conversion')
 a=((x^32768)>>6).reshape(-1,4)
 b=np.empty((len(a),5),dtype=np.uint8)
 b[:,0]=a[:,0]>>2;b[:,1]=((a[:,0]&3)<<6)|(a[:,1]>>4);b[:,2]=((a[:,1]&15)<<4)|(a[:,2]>>6);b[:,3]=((a[:,2]&63)<<2)|(a[:,3]>>8);b[:,4]=a[:,3]&255
 return b.tobytes()

class FlacRF:
 def __init__(self,path,start,samples,bank_samples=2080000,ffmpeg=None,ffprobe=None,timeout=30,prefetch_banks=2):
  if type(prefetch_banks) is not int or not 2<=prefetch_banks<=128:raise ValueError('prefetch_banks must be2..128')
  self.prefill_count=min(prefetch_banks,(samples+bank_samples-1)//bank_samples) if bank_samples>0 else 0
  if start<0 or start%16 or samples<=0 or samples%16 or not 0<bank_samples<=2080000 or bank_samples%16:raise ValueError('RF extent/alignment')
  self.ffmpeg=ffmpeg or shutil.which('ffmpeg');probe=ffprobe or shutil.which('ffprobe')
  if not self.ffmpeg or not probe:raise ValueError('ffmpeg and ffprobe are required for FLAC RF')
  p=subprocess.run([probe,'-v','error','-show_entries','stream=codec_name,sample_rate,channels,bits_per_raw_sample','-of','json',str(path)],capture_output=True,text=True,timeout=timeout,check=True)
  streams=json.loads(p.stdout)['streams']
  if len(streams)!=1 or streams[0].get('codec_name')!='flac' or streams[0].get('channels')!=1 or int(streams[0].get('bits_per_raw_sample',0))!=16:raise ValueError('expected mono 16-bit FLAC RF')
  self.metadata_rate=int(streams[0]['sample_rate'])
  if self.metadata_rate<=0:raise ValueError('invalid FLAC metadata sample rate')
  # Container clock is commonly 40 kHz; user times always denote 40 MSPS RF.
  seek=format(Decimal(start)/self.metadata_rate,'.12f')
  cmd=[self.ffmpeg,'-hide_banner','-loglevel','error','-xerror','-nostdin','-ss',seek,'-err_detect','crccheck+explode','-i',str(Path(path)),'-map','0:a:0','-af',f'atrim=end_sample={samples}','-c:a','pcm_s16le','-f','s16le','pipe:1']
  self.process=subprocess.Popen(cmd,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
  self.timeout=timeout;self.pending=queue.Queue(prefetch_banks);self.stop=threading.Event();self.error_tail=bytearray();self.remaining=samples;self.bank_samples=bank_samples;self.finished=False
  def errors():
   while True:
    b=self.process.stderr.read(1024)
    if not b:return
    self.error_tail.extend(b);del self.error_tail[:-4096]
  self.stderr_thread=threading.Thread(target=errors,daemon=True);self.stderr_thread.start()
  self.thread=threading.Thread(target=self._produce,args=(samples,),daemon=True);self.thread.start()
 def prefill(self):
  deadline=time.monotonic()+self.timeout
  while self.pending.qsize()<self.prefill_count and self.thread.is_alive():
   if time.monotonic()>deadline:raise TimeoutError('RF prebuffer startup stalled')
   time.sleep(.005)
 def _put(self,item):
  while not self.stop.is_set():
   try:self.pending.put(item,timeout=.1);return
   except queue.Full:pass
 def _produce(self,left):
  try:
   while left and not self.stop.is_set():
    n=min(left,self.bank_samples);raw=self.process.stdout.read(n*2)
    if len(raw)!=n*2:raise ValueError('compressed RF ended before requested extent')
    self._put(pack_pcm16(raw));left-=n
   if not self.stop.is_set():
    code=self.process.wait(timeout=self.timeout)
    if code:raise RuntimeError(f'FLAC decoder exit {code}: '+self.error_tail.decode(errors='replace'))
    self._put(None)
  except Exception as e:self._put(e)
 def _next(self):
  try:item=self.pending.get(timeout=self.timeout)
  except queue.Empty:raise TimeoutError('RF decompression stalled') from None
  if isinstance(item,Exception):raise item
  return item
 def read(self,size):
  n=min(self.remaining,self.bank_samples)
  if not n or size!=n*5//4:raise ValueError('unexpected compressed RF bank size')
  data=self._next()
  if data is None or len(data)!=size:raise ValueError('short compressed RF bank')
  self.remaining-=n;return data
 def finish(self):
  if self.remaining:raise ValueError('RF decoder not fully consumed')
  if not self.finished:
   if self._next() is not None:raise ValueError('unexpected extra RF output')
   self.finished=True
 def __enter__(self):return self
 def __exit__(self,kind,value,tb):
  try:
   if kind is None:self.finish()
  finally:
   self.stop.set()
   if self.process.poll() is None:
    if os.name=='nt':
     # Chocolatey may put a launcher in PATH; stop its decoder child as well.
     subprocess.run(['taskkill','/PID',str(self.process.pid),'/T','/F'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=5)
    else:self.process.terminate()
    try:self.process.wait(timeout=2)
    except subprocess.TimeoutExpired:self.process.kill();self.process.wait()
   self.thread.join(2);self.stderr_thread.join(2);self.process.stdout.close();self.process.stderr.close()
