"""Small filter-length ablation; not a fitted or promoted design."""
from pathlib import Path
import json
import numpy as np
from scipy.signal import firwin
from decoder import benchmark_six_burst_filter as m
R=Path(__file__).resolve().parents[1];fs=315e6/88*4;fsc=fs/4;original=m.Q.copy();result=[]
for taps in [15,23,31]:
 m.Q=original if taps==31 else np.rint(firwin(taps,[fsc-200000,fsc+200000],pass_zero=False,fs=fs)*131072).astype(np.int64)
 # Pad zeros to reuse the exact50->20 support-window implementation.
 effective=m.Q.copy();m.Q=np.pad(m.Q,((31-taps)//2,)*2)
 real=[]
 for name,targets in m.TARGETS.items():
  a=np.loadtxt(R/'tmp/burst-six-study'/name/'yc1.txt',dtype=np.int64);rows=[];accepted=lost=0
  for line in np.unique(a[:,0]):
   v=a[a[:,0]==line];v=v[np.argsort(v[:,1])]
   if len(v)!=50:continue
   z=m.inspect(v[:,2]+v[:,3],v[:,4].astype(bool));accepted+=z['filtered']['good'];lost+=z['raw']['good'] and not z['filtered']['good']
   if int(line) in targets:rows.append(dict(line=int(line),raw=z['raw'],filtered=z['filtered']))
  real.append(dict(name=name,filtered_good=int(accepted),lost_raw_good=int(lost),targets=rows))
 synthetic=[];n=np.arange(69,119)
 for kind in ['noise','noisy_colour']:
  rng=np.random.default_rng(421);raw=flt=guarded=0;errors=[]
  for _ in range(4000):
   phase=rng.uniform(-np.pi,np.pi);amp=0 if kind=='noise' else 20;noise=12 if kind=='noise' else 6
   x=np.rint((7+amp*((n>=76)&(n<112))*np.sin(n*np.pi/2+phase)+rng.normal(0,noise,50))*4096).astype(np.int64);z=m.inspect(x);raw+=z['raw']['good'];flt+=z['filtered']['good']
   expected=m.wrap(round(phase*65536/(2*np.pi))) if kind=='noisy_colour' else 4172
   guarded+=not z['raw']['good'] and z['filtered']['good'] and z['peak_ok'] and abs(m.wrap(z['filtered']['phase']-expected))<=2048
   if kind=='noisy_colour':errors.append(abs(m.wrap(z['filtered']['phase']-expected))*360/65536)
  synthetic.append(dict(kind=kind,cases=4000,raw_good=int(raw),filtered_good=int(flt),guarded_additions=int(guarded),median_phase_error_deg=float(np.median(errors)) if errors else None))
 result.append(dict(taps=taps,q17=effective.tolist(),coefficient_bits=max(abs(int(x)) for x in effective).bit_length()+1,real=real,synthetic=synthetic))
(R/'docs/burst-filter-length-study.json').write_text(json.dumps(result,indent=2)+'\n')
print(json.dumps([dict(taps=x['taps'],lost=sum(y['lost_raw_good'] for y in x['real']),targets=[(z['line'],z['filtered']['good']) for y in x['real'] for z in y['targets']],synthetic=x['synthetic']) for x in result],indent=2))
