"""Compare measured RTL sync events; real edge displacement is not true jitter."""
from pathlib import Path
import json,hashlib
import numpy as np
R=Path(__file__).resolve().parents[1];D=R/'tmp/sync-filter-study'
def events(p,kind):
 return np.array([[int(x) for x in s.split()[1:]] for s in p.read_text().splitlines() if s.startswith(kind+' ')],dtype=np.int64)
def sha(p):return hashlib.sha256(p.read_bytes()).hexdigest()
def match(a,b,limit=64):
 pairs=[];used=set();lost=[]
 for i,x in enumerate(a):
  j=int(np.argmin(abs(b-x))) if len(b) else -1
  if j<0 or abs(b[j]-x)>limit:lost.append(i)
  else:
   assert j not in used,'nonunique match';used.add(j);pairs.append((i,j))
 return pairs,lost,sorted(set(range(len(b)))-used)
def local_spacing(x):
 d=np.diff(x);keep=(d[:-1]>2400)&(d[:-1]<2700)&(d[1:]>2400)&(d[1:]<2700)
 residual=(x[1:-1]-(x[:-2]+x[2:])/2)[keep]
 return dict(triples=len(residual),rms_samples=float(np.sqrt(np.mean(residual**2))),p99_abs_samples=float(np.percentile(abs(residual),99)),peak_abs_samples=float(abs(residual).max()))
def audit(require_all=True):
 m=json.loads((D/'manifest.json').read_text());results=[]
 for c in m['cases']:
  d=Path(c['output'])
  if not (d/'survey.log').exists() or 'PASS: filtered sync study' not in (d/'survey.log').read_text():
   if require_all:raise AssertionError('incomplete '+c['name'])
   continue
  s=(d/'survey.log').read_text();assert 'Errors: 0, Warnings: 0' in s
  assert sha(Path(c['source']))==c['source_sha256']
  for file,key in [('filtered.hex','filter_sha256'),('deemp.hex','deemp_sha256')]:assert sha(d/file)==c[key]
  a=events(d/'baseline.txt','E');b=events(d/'filtered.txt','E')
  ag=a[(a[:,2]==1)&(a[:,3]==1)];bg=b[(b[:,2]==1)&(b[:,3]==1)]
  ax=ag[:,0]+ag[:,1]/256;bx=bg[:,0]+bg[:,1]/256;pairs,lost,new=match(ax,bx)
  delta=np.array([bx[j]-ax[i] for i,j in pairs]);fa=events(d/'baseline.txt','F');fb=events(d/'filtered.txt','F')
  fp,fl,fn=match(fa[:,0],fb[:,0]);parity=all(np.array_equal(fa[i,1:],fb[j,1:]) for i,j in fp)
  pa=events(d/'baseline.txt','P');pb=events(d/'filtered.txt','P')
  item=dict(name=c['name'],samples=c['n'],local_spacing_baseline=local_spacing(ax),local_spacing_filtered=local_spacing(bx),baseline_good_locked_edges=len(ag),filtered_good_locked_edges=len(bg),lost_good_edge_indices=ax[lost].tolist(),new_good_edge_indices=bx[new].tolist(),edge_displacement_samples=dict(median=float(np.median(delta)),rms=float(np.sqrt(np.mean(delta**2))),peak=float(abs(delta).max()),p99=float(np.percentile(abs(delta),99)),peak_baseline_index=float(ax[pairs[int(np.argmax(abs(delta)))][0]]),peak_filtered_index=float(bx[pairs[int(np.argmax(abs(delta)))][1]])),baseline_fields=fa.tolist(),filtered_fields=fb.tolist(),fields_matched=len(fp),fields_lost=fl,fields_added=fn,parity_preserved=parity,baseline_pulse_kinds={str(k):int(sum(pa[:,2]==k)) for k in [1,2,3]},filtered_pulse_kinds={str(k):int(sum(pb[:,2]==k)) for k in [1,2,3]},log_sha256=sha(d/'survey.log'))
  results.append(item)
  print(c['name'],'good',len(ag),'->',len(bg),'lost',len(lost),'new',len(new),'fields',len(fa),len(fb),'parity',parity,'delta',item['edge_displacement_samples'],flush=True)
 if require_all:
  raw=(D/'unit.log').read_bytes();unit=raw.decode('utf-16' if raw.startswith(bytes([255,254])) else 'utf-8-sig')
  assert 'Ran 6 tests' in unit and '\nOK' in unit and 'FAILED (' not in unit
  report=dict(status='MEASURED',scope='Precomputed causal Q18 FIR feeds actual sync/refine RTL. Every deemphasis sample is checked against actual RTL. Not synthesized FIR or hardware qualification.',manifest=m,results=results,synthetic_tests=dict(passed=6,log_sha256=sha(D/'unit.log')),source_sha256={n:sha(R/n) for n in ['rtl/video_deemphasis.sv','rtl/ntsc_sync.sv','rtl/ntsc_edge_refine.sv','sim/tb_sync_filter_study.sv','sim/run_sync_filter_study.do','decoder/sync_filter_study.py']})
  (R/'docs/sync-filter-study.json').write_text(json.dumps(report,indent=2)+'\n')
 return results
if __name__=='__main__':
 import sys
 audit('--partial' not in sys.argv)
