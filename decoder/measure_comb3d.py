"""Measure matching uncompressed snapshots; variations are not clean-truth error."""
import json,subprocess,hashlib
from pathlib import Path
import numpy as np
from scipy.signal import detrend
from PIL import Image,ImageDraw
p=Path('tmp/comb3d-comparison');r=json.load(open('docs/comb3d-comparison.json'));metrics={}
for scene in ['lightyears','text']:
 stats={};frames={}
 for mode in ['ntsc2d','ntsc3d']:
  f=p/f'{scene}-{mode}.png';b=subprocess.check_output(['tmp/ld-decode-run/tools/ffmpeg.exe','-v','error','-i',str(f),'-pix_fmt','rgb48le','-f','rawvideo','-'])
  a=np.frombuffer(b,dtype='<u2').reshape(488,760,3).astype(float)/257;frames[mode]=a
  roi=a[14:44,260:460] if scene=='lightyears' else a[25:105,200:550]
  y=roi@np.array([.299,.587,.114]);u=.493*(roi[:,:,2]-y);v=.877*(roi[:,:,0]-y)
  stats[mode]={k:float(np.std(detrend(x,axis=1))) for k,x in [('luma',y),('u',u),('v',v)]}
 stats['scope']='Line-detrended RMS in 8-bit-equivalent RGB units; one matching sky/background patch, not SNR or whole-clip proof.'
 stats['roi']='x260:460 y14:44' if scene=='lightyears' else 'x200:550 y25:105'
 metrics[scene]=stats
 canvas=Image.new('RGB',(1280,508),'white');d=ImageDraw.Draw(canvas)
 for i,mode in enumerate(['ntsc2d','ntsc3d']):
  im=Image.fromarray(np.clip(np.rint(frames[mode]),0,255).astype(np.uint8)).resize((640,480),Image.Resampling.LANCZOS);canvas.paste(im,(640*i,28));d.text((640*i+10,8),'2D' if i==0 else 'Adaptive 3D',fill='black')
 canvas.save(p/f'{scene}-comparison.png')
r['snapshot_metrics']=metrics;r['script_sha256']={n:hashlib.sha256(Path(n).read_bytes()).hexdigest() for n in ['decoder/compare_comb3d.py','decoder/measure_comb3d.py']}
Path('docs/comb3d-comparison.json').write_text(json.dumps(r,indent=2)+'\n');print(json.dumps(metrics,indent=2))
