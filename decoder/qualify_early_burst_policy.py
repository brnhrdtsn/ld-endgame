"""Bounded early-burst synthetic qualification; post-FM stimuli, not RF proof."""
from pathlib import Path
import contextlib,io,json,runpy
import numpy as np
from decoder.fixed_burst import measure,wrap
from decoder.early_burst_policy import Recovery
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
def max_run(g):
 runs=np.diff(np.r_[0,(~g).astype(int),0]);starts=np.flatnonzero(runs==1);ends=np.flatnonzero(runs==-1)
 return int(max(ends-starts,default=0))
def guarded(raw,candidate,prediction,valid,peak,limit):
 policy=Recovery();policy.step(line=10000,epoch=1,raw=dict(good=True,phase=wrap(prediction+32768)),candidate={})
 return policy.step(line=12542,epoch=1,raw=raw,candidate=candidate,supported=True,max_gap=max_run(valid),total_bad=int(sum(~valid)),peak_ire=peak,peak_limit=limit)['recovered']
results=[]
for kind in ['clean','noisy','weak','absent','white_noise','strong_noise','phase_jump','coherent_interference','three_rejected','long_gap']:
 accepted=phase_count=0;errors=[];bounded={k:0 for k in [32,48,64,96]}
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
  phase_count+=out['good'] and abs(wrap(out['phase']-prediction))<=2048
  central=v[int(pos[0]):int(pos[-1])+1]*scale/4096
  peak=float(max(abs(central-central.mean())))
  # Force recovery-only evaluation; raw acquisition is tested separately below.
  for limit in bounded:bounded[limit]+=guarded(dict(good=False,phase=0),out,prediction,valid,peak,limit)
  if kind in ['clean','noisy','three_rejected']:errors.append(abs(wrap(out['phase']-expected))*360/65536)
 results.append(dict(kind=kind,cases=4000,accepted=int(accepted),phase_guard_accept=int(phase_count),bounded_recovery=bounded,max_phase_error_deg=max(errors) if errors else None,median_phase_error_deg=float(np.median(errors)) if errors else None))
assert results[0]['accepted']==4000
assert next(r for r in results if r['kind']=='absent')['accepted']==0
real=[];preserved=0;targets_pass=0
for case in m['report']:
 stage=R/'tmp/weak-burst-stages'/case['name']/'stages.txt'
 a=np.array([list(map(int,t.split()[1:])) for t in stage.read_text().splitlines() if t.startswith('D ')]);a=a[np.argsort(a[:,0])]
 good=a[:,2].astype(bool);minimal=np.interp(a[:,0],a[good,0],a[good,1]);policy=Recovery();target=None
 events={int(t.split()[1]):list(map(int,t.split()[1:])) for t in (stage.parent/'events1.txt').read_text().splitlines() if t.startswith('PHASE ')}
 for row in case['rows']:
  lo=row['pixel84_rf'];hi=row['pixel103_rf'];support=(a[:,0]>=lo-87)&(a[:,0]<=hi+88);central=(a[:,0]>=lo)&(a[:,0]<=hi)
  v=minimal[central]*case['early_branch_amplitude_scale']/4096;peak=float(max(abs(v-v.mean())))
  features=dict(supported=bool(np.all(a[support,3])) and bool(np.all(good[support][[0,-1]])),max_gap=max_run(good[support]),total_bad=int(sum(~good[support])),peak_ire=peak)
  raw=row['paths']['actual'];out=policy.step(line=row['line'],epoch=1,raw=raw,candidate=row['paths']['early_burst_minimal_repair'],discontinuity=bool(events[row['line']][3]),**features)
  if raw['good']:assert out['good'] and not out['recovered'] and out['phase']==raw['phase'];preserved+=1
  if row['line']==case['target']:target=dict(name=case['name'],line=row['line'],features=features,result=out)
 assert target is not None;targets_pass+=target['result']['recovered'];real.append(target)
assert targets_pass==6
# State/guard boundaries: actual implementation, independent directed expectations.
checks=0
base=dict(line=12542,epoch=1,raw=dict(good=False,phase=0),candidate=dict(good=True,phase=wrap(1000+32768)),supported=True,max_gap=3,total_bad=6,peak_ire=64)
for delta,expected in [({},True),({'max_gap':4},False),({'total_bad':7},False),({'peak_ire':64.01},False),({'supported':False},False),({'discontinuity':True},False),({'epoch':2},False),({'line':10000},False),({'line':9999},False),({'line':12663},False),({'candidate':dict(good=False,phase=wrap(1000+32768))},False),({'candidate':dict(good=True,phase=wrap(1000+32768+2049))},False)]:
 p=Recovery();p.step(line=10000,epoch=1,raw=dict(good=True,phase=1000),candidate={});assert p.step(**dict(base,**delta))['recovered']==expected;checks+=1
p=Recovery();assert not p.step(**base)['good'];checks+=1
p=Recovery();p.step(line=10000,epoch=1,raw=dict(good=True,phase=1000),candidate={})
for i in range(1,6):
 assert p.step(**dict(base,line=10000+i*2542,candidate=dict(good=True,phase=wrap(1000+i*32768))))['recovered']==(i<=2);checks+=1
report=dict(real=real,preserved_raw_good=preserved,directed_checks=checks,synthetic=results,limits='Offline fixed TBC coordinates and post-FM synthetic stimuli. Actual support and event gap flags checked on local real windows. Synthetic recovery trials assume established history, force raw rejection and are not full decoder false-positive rates. Coherent interference remains ambiguous. No RTL schedule/resource/integration qualification or hardware changes.')
(R/'docs/early-burst-policy.json').write_text(json.dumps(report,indent=2)+'\n')
print(json.dumps(report,indent=2))
