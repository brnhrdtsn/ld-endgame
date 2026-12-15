"""Audit the two remaining edge12 Ninja bands from connected video RTL."""
from pathlib import Path
import json,re,hashlib
import numpy as np
R=Path(__file__).resolve().parents[1]
def main():
 cases=[]
 for field,base,pulses in [(170465528,170265520,[171018196,171018287]),(179141170,178941168,[179659550,179659649])]:
  d=R/f'tmp/edge12-followup-{field}';log=(d/'simulation.log').read_text();assert 'PASS: diagnostic replay' in log and 'Errors: 0, Warnings: 0' in log
  a=np.loadtxt(d/'pixels.txt',dtype=np.int64);a=a[a[:,0]==field];assert len(a) and np.all(a[:,1]==a[0,1]);rows=a[:,2]-21;cols=a[:,3]-136
  assert np.all((rows>=0)&(rows<240)&(cols>=0)&(cols<752)) and len(np.unique(rows*752+cols))==len(a)
  present=np.zeros((240,752),bool);present[rows,cols]=a[:,7].astype(bool)
  p=(np.arange(480)-int(a[0,1]))/2;lo=np.clip(np.floor(p).astype(int),0,239);hi=np.clip(np.ceil(p).astype(int),0,239);bob=present[lo,16:736]&present[hi,16:736]
  fm=np.loadtxt(d/'capture.fm',dtype=np.int64,converters={0:lambda x:int(x,16)});near=fm[pulses[0]-base-512:pulses[-1]-base+512];assert np.all(near&(1<<24))
  events=(d/'events.txt').read_text().splitlines();evidence=[]
  for line in events:
   m=re.match(r'(?:PULSE|CANCEL|DROP|DROP_DETAIL|REFINE|EDGE) (\d+)',line)
   if m and pulses[0]-3000<=int(m[1])<=pulses[-1]+3000:evidence.append(line)
  assert all(f'PULSE {v} 2 1' in events for v in pulses)
  cases.append(dict(field=field,base=base,source_start=24000000000+base-39900000,match_lead=12,repair_limit=96,pixels=len(a),parity=int(a[0,1]),missing_rows=np.flatnonzero(~present.any(axis=1)).tolist(),invalid_emitted_luma=int(sum(a[:,7]==0)),black_bob_rows=np.flatnonzero(~bob.any(axis=1)).tolist(),split_pulse_starts=pulses,fm_valid_near_event=True,events=evidence,sha256={n:hashlib.sha256((d/n).read_bytes()).hexdigest() for n in ['capture.fm','simulation.log','pixels.txt','events.txt','coefficients.bin']}))
 report=dict(status='REPRODUCED',cause='Split horizontal sync classified as two short equalizing pulses; each triggers vertical_event cancellation, followed by missed-H interval rejection.',scope='Integer RF/FM oracle into current connected post-FM RTL; physical display buffer not simulated.',cases=cases,production_changed=False,board_changed=False)
 (R/'docs/ninja-split-sync.json').write_text(json.dumps(report,indent=2)+'\n');print(json.dumps([{k:v for k,v in c.items() if k not in ['events','sha256']} for c in cases],indent=2))
if __name__=='__main__':main()
