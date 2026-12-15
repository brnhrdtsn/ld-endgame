"""Audit connected-video recovery with the causal sync-only filter."""
from pathlib import Path
import json,hashlib
import numpy as np
R=Path(__file__).resolve().parents[1];D=R/'tmp/sync-filter-study'
def sha(p):return hashlib.sha256(p.read_bytes()).hexdigest()
def render_first():
 from PIL import Image,ImageDraw
 target=170465528
 sources=[('Baseline',R/f'tmp/edge12-followup-{target}/pixels.txt',target),('3-sample hold',R/f'tmp/sync-hold-{target}/pixels.txt',target),('0.5 MHz sync filter',D/f'split-{target}/pixels.txt',None)]
 canvas=Image.new('RGB',(2160,510),(30,30,30));draw=ImageDraw.Draw(canvas)
 for j,(label,p,f) in enumerate(sources):
  a=np.loadtxt(p,dtype=np.int64)
  if f is None:
   fields=np.unique(a[:,0]);f=int(fields[np.argmin(abs(fields-target))])
  a=a[a[:,0]==f];out=np.zeros((240,752,3),np.uint8)
  out[a[:,2]-21,a[:,3]-136]=np.rint(np.clip(a[:,4:7],0,65536)*255/65536).astype(np.uint8)
  panel=Image.fromarray(out[:,16:736]).resize((720,480),Image.Resampling.NEAREST)
  canvas.paste(panel,(720*j,30));draw.text((720*j+10,10),label,fill=(255,255,255))
 canvas.save(D/'comparison.png')
def main():
 results=[]
 for target in [170465528,179141170]:
  d=D/f'split-{target}';log=(d/'video.log').read_text();assert 'PASS: diagnostic replay' in log and 'Errors: 0, Warnings: 0' in log
  a=np.loadtxt(R/f'tmp/edge12-followup-{target}/pixels.txt',dtype=np.int64);a=a[a[:,0]==target]
  b=np.loadtxt(d/'pixels.txt',dtype=np.int64);fields=np.unique(b[:,0]);f=int(fields[np.argmin(abs(fields-target))]);assert abs(f-target)<=64;b=b[b[:,0]==f]
  assert np.all(b[:,1]==a[0,1]);kb=(b[:,2]-21)*752+b[:,3]-136;ka=(a[:,2]-21)*752+a[:,3]-136
  assert np.array_equal(np.sort(kb),np.arange(240*752)) and np.all(b[:,7]==1)
  b=b[np.argsort(kb)];delta=(np.clip(b[ka,4:7],0,65536)-np.clip(a[:,4:7],0,65536))*255/65536
  hold=np.loadtxt(R/f'tmp/sync-hold-{target}/pixels.txt',dtype=np.int64);hold=hold[hold[:,0]==target];kh=(hold[:,2]-21)*752+hold[:,3]-136;hold=hold[np.argsort(kh)]
  dh=(np.clip(b[:,4:7],0,65536)-np.clip(hold[:,4:7],0,65536))*255/65536
  results.append(dict(baseline_field=target,filtered_field=f,parity=int(b[0,1]),pixels=len(b),valid_luma=int(sum(b[:,7]==1)),colour_good=int(sum(b[:,8]==1)),baseline_colour_good=int(sum(a[:,8]==1)),hold_colour_good=int(sum(hold[:,8]==1)),recovered_pixels=len(b)-len(a),recovered_rows=sorted(set(b[:,2]-21)-set(a[:,2]-21)),common_rgb_vs_damaged_rms_8bit=float(np.sqrt(np.mean(delta**2))),common_rgb_vs_damaged_peak_8bit=float(abs(delta).max()),rgb_vs_hold_rms_8bit=float(np.sqrt(np.mean(dh**2))),rgb_vs_hold_peak_8bit=float(abs(dh).max()),sha256={n:sha(d/n) for n in ['filtered.hex','pixels.txt','events.txt','video.log','coefficients.bin']}))
 report=dict(status='PASS',scope='Precomputed causal FIR into actual connected post-FM video RTL; picture samples unchanged. Physical HDMI/memory and synthesized FIR not tested. Differences from baseline/hold are not reference quality scores.',cases=results,staged_source_sha256={n:sha(D/n) for n in ['ntsc_video_early_filtered.sv','tb_video_row_filtered.sv','run_video.do']},lookup_sha256=sha(R/'sim/sync_filter_lookup.sv'))
 render_first();report['comparison_sha256']=sha(D/'comparison.png')
 (R/'docs/sync-filter-video.json').write_text(json.dumps(report,indent=2,default=int)+'\n');print(json.dumps(results,indent=2,default=int))
if __name__=='__main__':main()
