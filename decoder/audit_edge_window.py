"""Audit the opt-in 12-sample sync matching experiment against default six."""
from pathlib import Path
import json,re,hashlib
import numpy as np
R=Path(__file__).resolve().parents[1];D=R/'tmp/edge-window12'
def sha(p):return hashlib.sha256(p.read_bytes()).hexdigest()
def clean(p,marker):
 s=p.read_text();assert marker in s and not any(x in s for x in ['** Error:','** Fatal:','** Warning:']);return s

def main():
 for lead in [6,12]:clean(R/f'tmp/edge-window{lead}/directed.log','preservation 31 cases')
 clean(D/'simulation.log','PASS: diagnostic replay')
 a=np.loadtxt(R/'tmp/ninja-residual-279241496/pixels.txt',dtype=np.int64);a=a[a[:,0]==279241496]
 b=np.loadtxt(D/'pixels.txt',dtype=np.int64);b=b[b[:,0]==279241496];key=(b[:,2]-21)*752+b[:,3]-136
 assert len(b)==180480 and np.array_equal(np.sort(key),np.arange(180480)) and np.all(b[:,7]==1)
 b=b[np.argsort(key)];ak=(a[:,2]-21)*752+a[:,3]-136;delta=(np.clip(b[ak,4:7],0,65536)-np.clip(a[:,4:7],0,65536))*255/65536
 peak=int(np.argmax(abs(delta).max(axis=1)))
 surveys=[]
 for c in json.loads((D/'survey-cases.json').read_text()):
  d=R/c['directory'];assert sha(d/'capture.fm')==c['sha256'];s=clean(d/'survey.log','PASS: sync edge survey')
  m=re.search(r'samples=(\d+) fields=(\d+) edges=(\d+) preserved=(\d+) recovered=(\d+) rejected=(\d+)',s);assert m
  surveys.append(dict(case=c,counts=dict(zip(['samples','fields','edges','preserved','recovered','rejected'],map(int,m.groups()))),log_sha256=sha(d/'survey.log'),events_sha256=sha(d/'survey.txt')))
 report=dict(status='SIMULATION_PASS',default_lead=6,candidate_lead=12,directed_cases_per_setting=31,field=279241496,pixels=180480,recovered_pixels=len(b)-len(a),invalid_luma=0,existing_rgb_rms_8bit=float(np.sqrt(np.mean(delta**2))),existing_rgb_peak_8bit=float(abs(delta).max()),peak_row=int(a[peak,2]-21),peak_column=int(a[peak,3]-136),surveys=surveys,fit_performed=False,board_changed=False,clean_reference_quality_proof=False,evidence_sha256={n:sha(D/n) for n in ['capture.fm','simulation.log','pixels.txt','events.txt']})
 (R/'docs/sync-edge-window.json').write_text(json.dumps(report,indent=2)+'\n');print(json.dumps({k:v for k,v in report.items() if k not in ['surveys','evidence_sha256']},indent=2))
if __name__=='__main__':main()
