"""Bounded early-burst synthetic qualification; post-FM stimuli, not RF proof."""
from pathlib import Path
import contextlib,io,json,runpy
import numpy as np
from decoder.fixed_burst import measure,wrap
R=Path(__file__).resolve().parents[1]
with contextlib.redirect_stdout(io.StringIO()):
 m=runpy.run_module('decoder.trace_weak_burst_analysis')
fir=m['fir'];table=m['tbc_coeffs'](R/'tmp/weak-burst-stages/low/coefficients.bin')
q=m['bq'];scale=abs(m['h']*m['hlp']);FS=m['FS'];FSC=m['FSC']
rng=np.random.default_rng(11012026);x=np.arange(1024);origin=400.
pos=origin+np.arange(20)*FS/(4*FSC);base=np.floor(pos).astype(int);phase=np.floor((pos-base)*256).astype(int);indices=base[:,None]+np.arange(-47,49)
angle=2*np.pi*FSC*(x-origin)/FS;env=((x>=origin-8*FS/(4*FSC))&(x<origin+28*FS/(4*FSC)))
def evaluate(v):
 f=np.rint(fir(v,q)*scale).astype(np.int64)
 samples=(np.sum(f[indices]*table[phase],axis=1)+65536)>>17
 return measure(samples)
results=[]
for kind in ['clean','noisy','weak','absent','white_noise','strong_noise','phase_jump','coherent_interference','three_rejected','long_gap']:
 accepted=guarded=0;errors=[]
 for trial in range(4000):
  phi=rng.uniform(-np.pi,np.pi);amp=4 if kind=='weak' else 0 if kind in ['absent','white_noise','strong_noise'] else 20
  noise=40 if kind=='strong_noise' else 12 if kind=='white_noise' else 3 if kind=='noisy' else 0
  a=angle+phi+(np.where(x>=pos[10],np.pi/2,0) if kind=='phase_jump' else 0)
  envelope=np.ones(1024) if kind=='coherent_interference' else env
  v=np.rint((amp*envelope*np.sin(a)+rng.normal(0,noise,len(x)))*4096/scale).astype(np.int64)
  valid=np.ones(len(x),bool)
  if kind in ['three_rejected','long_gap']:
   start=int(rng.integers(int(pos[0]),int(pos[-1])));valid[start:start+(3 if kind=='three_rejected' else 67)]=False
   v=np.rint(np.interp(x,x[valid],v[valid])).astype(np.int64)
  out=evaluate(v);accepted+=out['good'];expected=wrap(round(phi*65536/(2*np.pi)))
  # Existing colour history is assumed, never established by this filtered window.
  prediction=4172 if kind in ['white_noise','strong_noise','coherent_interference'] else expected
  guarded+=out['good'] and abs(wrap(out['phase']-prediction))<=2048
  if kind in ['clean','noisy','three_rejected']:errors.append(abs(wrap(out['phase']-expected))*360/65536)
 results.append(dict(kind=kind,cases=4000,accepted=int(accepted),phase_guard_accept=int(guarded),max_phase_error_deg=max(errors) if errors else None,median_phase_error_deg=float(np.median(errors)) if errors else None))
assert results[0]['accepted']==4000
assert next(r for r in results if r['kind']=='absent')['accepted']==0
real=[]
for case in m['report']:
 rows=case['rows'];target=next(r for r in rows if r['line']==case['target']);prior=[r for r in rows if r['line']<case['target'] and r['paths']['actual']['good']]
 p=prior[-1] if prior else None;branch=target['paths']['early_burst_minimal_repair']
 pred=wrap(p['paths']['actual']['phase']+round((target['line']-p['line'])/2542)*32768) if p else None
 real.append(dict(name=case['name'],line=case['target'],actual=target['paths']['actual'],candidate=branch,raw_prior_phase_error=wrap(branch['phase']-pred) if p else None,guard2048=bool(p and branch['good'] and abs(wrap(branch['phase']-pred))<=2048)))
report=dict(real=real,synthetic=results,limits='Offline fixed TBC coordinates; synthetic post-FM stimuli, no RF noise/power-gate model. Guard counts assume established history; no integrated support/gap/scheduler qualification. Long-gap interpolation is diagnostic, not an approved recovery policy. Coherent interference is deliberately ambiguous. No hardware changes.')
(R/'docs/early-burst-qualification.json').write_text(json.dumps(report,indent=2)+'\n')
print(json.dumps(report,indent=2))
