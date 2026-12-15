"""Bounded 0.5 MHz sync-only filter study; production video is untouched."""
from pathlib import Path
import json,hashlib
import numpy as np
from scipy.signal import firwin
from numba import njit
from decoder.fixed_deemphasis import Filter,parameters
R=Path(__file__).resolve().parents[1];D=R/'tmp/sync-filter-study'
def sha(p):return hashlib.sha256(p.read_bytes()).hexdigest()
@njit
def deemp(x,good,b0,b1,c,settle):
 out=np.zeros(len(x),np.int64);valid=np.zeros(len(x),np.bool_);xp=0;yp=0;remaining=settle
 for i in range(len(x)):
  if not good[i]:xp=0;yp=0;remaining=settle;continue
  y=(b0*x[i]+b1*xp+c*yp+65536)//131072
  clipped=y>8388607 or y< -8388608;y=max(-8388608,min(8388607,y))
  out[i]=y;valid[i]=remaining==0 and not clipped;remaining=max(0,remaining-1);xp=x[i];yp=y
 return out,valid

def prepare():
 D.mkdir(exist_ok=True)
 h=firwin(65,500000,fs=40000000);q=np.floor(h*262144+.5).astype(np.int64);q[32]+=262144-q.sum()
 assert np.array_equal(q,q[::-1]) and q.sum()==262144
 # Independent integer oracle check, including invalid/clipped/full-range input.
 rng=np.random.default_rng(28);x=rng.integers(-8388608,8388608,10000,dtype=np.int64);good=rng.random(len(x))>.003
 y,v=deemp(x,good,*parameters('NTSC'));f=Filter('NTSC')
 for i in range(len(x)):
  a,b,_=f.step(int(x[i]),bool(good[i]));assert a==y[i] and b==v[i]
 cases=json.loads((R/'tmp/sync-end-hold-unit/survey-cases.json').read_text())
 cases += [dict(name=f'split-{field}',directory=f'tmp/edge12-followup-{field}',base=base,n=1000000) for field,base in [(170465528,170265520),(179141170,178941168)]]
 for c in cases:
  source=R/c['directory']/'capture.fm';packed=np.loadtxt(source,dtype=np.int64,converters={0:lambda s:int(s,16)});assert len(packed)==c['n']
  x=packed&0xffffff;x=np.where(x&0x800000,x-0x1000000,x);good=(packed>>24)!=0
  y,v=deemp(x,good,*parameters('NTSC'))
  z=(np.convolve(y,q)[:len(y)]+131072)//262144
  valid=np.convolve(v.astype(np.int64),np.ones(65,dtype=np.int64))[:len(y)]==65
  assert np.all((z>=-8388608)&(z<=8388607))
  floating=np.convolve(y,h)[:len(y)];err=(z[valid]-floating[valid])/4096
  out=D/c['name'];out.mkdir(exist_ok=True)
  np.savetxt(out/'filtered.hex',(z&0xffffff)|(valid.astype(np.int64)<<24),fmt='%07x')
  # Also save expected deemphasis, checked sample-for-sample by actual RTL.
  np.savetxt(out/'deemp.hex',(y&0xffffff)|(v.astype(np.int64)<<24),fmt='%07x')
  c.update(source=str(source),source_sha256=sha(source),output=str(out),filter_sha256=sha(out/'filtered.hex'),deemp_sha256=sha(out/'deemp.hex'),quant_error_ire_rms=float(np.sqrt(np.mean(err**2))),quant_error_ire_peak=float(abs(err).max()))
  print(c['name'],c['quant_error_ire_peak'],flush=True)
 report=dict(coefficients_q18=q.tolist(),group_delay_samples=32,cutoff_hz=500000,sample_rate_hz=40000000,taps=65,cases=cases,scope='Reference-like extra FIR on our deemphasized video; not an identical ld-decode frontend.')
 (D/'manifest.json').write_text(json.dumps(report,indent=2)+'\n')
if __name__=='__main__':prepare()
