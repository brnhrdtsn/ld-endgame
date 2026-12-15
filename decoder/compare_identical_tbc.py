"""Compare separated Y/C on identical existing TBC; common RGB for viewing."""
import json,hashlib,subprocess
from pathlib import Path
import numpy as np
from PIL import Image,ImageDraw
from scipy.signal import detrend
from decoder.fixed_ntsc_comb import separate
from decoder.fixed_ntsc_rgb import decode
from decoder.diagnose_picture_noise import spectrum
ROOT=Path.cwd();OUT=ROOT/'tmp/identical-tbc-comb';TOOL=ROOT/'tmp/ld-decode-run/tools/ld-chroma-decoder.exe'

def export(scene,mode,tbc,meta,frame):
 out=OUT/f'{scene}-{mode}.yuv';cmd=[str(TOOL),'-f',mode,'-t','1','-p','yuv','--4fsc','--chroma-nr','0','--luma-nr','0','-s',str(frame),'-l','1','--input-json',str(meta),str(tbc),str(out)]
 with (OUT/f'{scene}-{mode}.log').open('wb') as log:subprocess.run(cmd,stdout=log,stderr=log,check=True)
 planes=1 if mode=='mono' else 3
 assert out.stat().st_size==planes*525*910*2
 return np.fromfile(out,dtype='<u2').reshape(planes,525,910),cmd

def run():
 OUT.mkdir(exist_ok=True,parents=True);results=[]
 specs=[('sky',Path('tmp/obs-review/lightyears.tbc'),Path('tmp/obs-review/lightyears.tbc.json'),167,(slice(26,41),slice(392,592))),('text',Path('tmp/ld-decode-run/text.tbc'),Path('tmp/ld-decode-run/text-vbi.json'),16,(slice(30,65),slice(300,650)))]
 for scene,tbc,meta,frame,roi in specs:
  metadata=json.loads(meta.read_text());v=metadata['videoParameters'];black=v['black16bIre'];white=v['white16bIre'];blank=v['blanking16bIre'];slope=(white-blank)/100
  fields=np.memmap(tbc,dtype='<u2',mode='r',shape=(len(metadata['fields']),263,910));idx=2*(frame-1)
  assert metadata['fields'][idx]['isFirstField'] and not metadata['fields'][idx+1]['isFirstField']
  raw=np.asarray(fields[idx],float);x=np.floor((raw-blank)/slope*4096+.5).astype(np.int64)
  mono,mc=export(scene,'mono',tbc,meta,frame);ld,lc=export(scene,'ntsc2d',tbc,meta,frame)
  def invert(a):return black+(a.astype(float)-4096)*(white-black)/(219*256)
  # Check line weaving, scale, byte order and selected frame against direct mono.
  mono_raw=invert(mono[0,::2]);interior=(slice(24,250),slice(152,872))
  calibration_mask=(mono[0,::2][interior]>256)&(mono[0,::2][interior]<65216)
  calibration=np.max(abs(mono_raw[interior]-raw[interior])[calibration_mask]);assert calibration<1,(scene,calibration)
  ly=(invert(ld[0,::2])-blank)/slope;lc_wave=(raw-blank)/slope-ly
  assert not np.any((ld[0,::2][roi]<=256)|(ld[0,::2][roi]>=65216))
  good=np.ones(x.shape,bool);pairs=np.ones(len(x),bool);pairs[0]=False
  ours=separate(x,good,pairs);full=separate(x,good,pairs,mode=1)
  prev=np.vstack([full['h'][:1],full['h'][:-1]]);nxt=np.vstack([full['h'][1:],full['h'][-1:]])
  c3=(2*full['h']-prev-nxt+2)//4
  # Controlled diagnostic ablation of horizontal bandpass only: [-1,0,2,0,-1]/4.
  h5=(2*x-np.roll(x,2,axis=1)-np.roll(x,-2,axis=1)+2)//4;p5=np.vstack([h5[:1],h5[:-1]])
  c5=h5-(ours['weight']*(h5+p5)+4096)//8192
  cases={'our_adaptive':(ours['y'],ours['c']),'our_full2line':(full['y'],full['c']),'our_full3line':(x-c3,c3),'five_tap_our_adaptive':(x-c5,c5),'ld_ntsc2d':(np.rint(ly*4096).astype(np.int64),np.rint(lc_wave*4096).astype(np.int64))}
  stats={};rgb_qual={}
  for name,(y,c) in cases.items():
   stats[name]={'y':spectrum(y[roi]/4096),'c':spectrum(c[roi]/4096)}
   # Same burst-referenced colour decoder for both, avoiding a downstream confound.
   colour=decode(y,c,x,ours['valid'])
   stats[name]['demodulated_uv_rms_ire']={axis:float(np.std(detrend(colour[axis][roi]/4096,axis=1))) for axis in ['u','v']}
   neutral=decode(np.full_like(y,50*4096),c,x,ours['valid'])['rgb']
   chroma=np.clip((neutral[21:261,152:872]*255+32768)//65536,0,255).astype(np.uint8)
   Image.fromarray(chroma).resize((640,480),Image.Resampling.NEAREST).save(OUT/f'{scene}-{name}-chroma.png')
   rgb_qual[name]=int(colour['valid'][21:261,152:872].sum())
   np.savez_compressed(OUT/f'{scene}-{name}.npz',x=x,y=y,c=c,rgb=colour['rgb'])
   rgb=np.clip((colour['rgb'][21:261,152:872]*255+32768)//65536,0,255).astype(np.uint8)
   Image.fromarray(rgb).resize((640,480),Image.Resampling.NEAREST).save(OUT/f'{scene}-{name}.png')
   gray=np.clip((y[21:261,152:872]/4096-7.5)*255/92.5,0,255).astype(np.uint8)
   Image.fromarray(gray).resize((640,480),Image.Resampling.NEAREST).save(OUT/f'{scene}-{name}-luma.png')
  item=dict(scene=scene,frame_1based=frame,field_index_0based=idx,tbc=str(tbc),metadata=str(meta),input_field_sha256=hashlib.sha256(np.asarray(fields[idx],dtype='<u2').tobytes()).hexdigest(),mono_max_error_tbc_code=float(calibration),mono_clipped_pixels_excluded=int((~calibration_mask).sum()),ld_active_y_clipped_pixels=int(((ld[0,::2][interior]<=256)|(ld[0,::2][interior]>=65216)).sum()),q12_max_input_error_ire=float(np.max(abs(x/4096-(raw-blank)/slope))),roi=[roi[0].start,roi[0].stop,roi[1].start,roi[1].stop],mean_our_comb_weight=float(ours['weight'][roi].mean()/4096),statistics=stats,colour_qualified=rgb_qual,commands=[mc,lc])
  results.append(item);print(scene,json.dumps(stats),flush=True)
  for suffix in ['', '-luma', '-chroma']:
   panel=Image.new('RGB',(1280,508),'white');d=ImageDraw.Draw(panel)
   for i,name in enumerate(['our_adaptive','ld_ntsc2d']):
    panel.paste(Image.open(OUT/f'{scene}-{name}{suffix}.png'),(640*i,28));d.text((640*i+10,7),'Our 2D' if i==0 else 'ld-decode 2D (same TBC/common RGB)',fill='black')
   panel.save(OUT/f'{scene}-comparison{suffix}.png')
 report=dict(scope='Same TBC input, no RF/FM/TBC differences. Black-box ld output Y inverse-scaled after mono calibration; C reconstructed as original composite minus Y. Q12 conversion error bounded. Identical downstream RGB, no deinterlacing; field repeat only. No FPGA changes.',source_reference='https://github.com/harrypm/tbc-tools/tree/v3.2.5/src/ld-chroma-decoder',cases=results)
 report['hashes']={str(p):hashlib.sha256(p.read_bytes()).hexdigest() for p in [Path(__file__),TOOL]+list(OUT.glob('*.cpp'))+list(OUT.glob('*.h'))+list(OUT.glob('*-mono.yuv'))+list(OUT.glob('*-ntsc2d.yuv'))}
 Path('docs/identical-tbc-comb.json').write_text(json.dumps(report,indent=2)+'\n')
if __name__=='__main__':run()
