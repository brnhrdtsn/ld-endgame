"""Audit opt-in sync hold against connected video and independent real traces."""
from pathlib import Path
import hashlib,json
import numpy as np
R=Path(__file__).resolve().parents[1]
def sha(p): return hashlib.sha256(p.read_bytes()).hexdigest()
def main():
    cases=[]
    for field in (170465528,179141170):
        old=R/f'tmp/edge12-followup-{field}'; new=R/f'tmp/sync-hold-{field}'
        log=(new/'simulation.log').read_text()
        assert 'PASS: diagnostic replay' in log and 'Errors: 0, Warnings: 0' in log
        assert sha(old/'capture.fm')==sha(new/'capture.fm')
        a=np.loadtxt(old/'pixels.txt',dtype=np.int64);a=a[a[:,0]==field]
        b=np.loadtxt(new/'pixels.txt',dtype=np.int64);b=b[b[:,0]==field]
        assert len(b)==240*752 and np.all(b[:,7]==1)
        assert np.all(b[:,1]==a[0,1])
        ka=(a[:,2]-21)*752+a[:,3]-136;kb=(b[:,2]-21)*752+b[:,3]-136
        assert np.array_equal(np.sort(kb),np.arange(240*752))
        bykey=b[np.argsort(kb)];diff=(np.clip(bykey[ka,4:7],0,65536)-np.clip(a[:,4:7],0,65536))*255/65536
        cases.append(dict(field=field,pixels=len(b),parity=int(b[0,1]),recovered_pixels=len(b)-len(a),recovered_rows=sorted(set(b[:,2]-21)-set(a[:,2]-21)),common_rgb_8bit_difference_rms=float(np.sqrt(np.mean(diff**2))),common_rgb_8bit_difference_peak=float(np.max(np.abs(diff))),sha256={n:sha(new/n) for n in ['capture.fm','pixels.txt','events.txt','simulation.log','coefficients.bin']}))
    surveys=[]
    for c in json.loads((R/'tmp/sync-end-hold-unit/survey-cases.json').read_text()):
        d=R/c['directory']; log=(d/'survey.log').read_text()
        assert 'PASS: sync hold survey' in log and 'Errors: 0, Warnings: 0' in log
        assert sha(d/'capture.fm')==c['sha256']
        a=(d/'baseline.txt').read_text().splitlines();b=(d/'candidate.txt').read_text().splitlines()
        counts={}
        for kind in ('P','F','E'):
            x=[s for s in a if s.startswith(kind+' ')];y=[s for s in b if s.startswith(kind+' ')]
            assert x==y,(c['name'],kind,[(i,j) for i,j in zip(x,y) if i!=j][:10])
            counts[kind]=len(x)
        surveys.append(dict(name=c['name'],base=c['base'],samples=c['n'],exact_event_counts=counts,sha256={n:sha(d/n) for n in ['capture.fm','baseline.txt','candidate.txt','survey.log']}))
    unit=R/'tmp/sync-end-hold-unit/unit.log'
    assert 'PASS: sync end hold 13 cases' in unit.read_text() and 'Errors: 0, Warnings: 0' in unit.read_text()
    golden=sorted((R/'tmp/sync-end-hold-unit').glob('golden-*.log'))
    golden=[p for p in golden if not p.name.endswith('-console.log')]
    assert len(golden)==4
    for p in golden: assert 'PASS: NTSC sync' in p.read_text() and 'Errors: 0, Warnings: 0' in p.read_text()
    report=dict(status='PASS',hold_samples=3,default_hold_samples=0,match_lead=12,repair_limit=96,scope='Integer RF/FM oracle through connected post-FM RTL; no physical HDMI or fit qualification.',cases=cases,surveys=surveys,directed_cases=13,golden_sha256={p.name:sha(p) for p in golden},unit_sha256=sha(unit),source_sha256={n:sha(R/n) for n in ['rtl/ntsc_sync.sv','rtl/ntsc_edge_refine.sv']},board_changed=False,fit_performed=False)
    (R/'docs/sync-end-hold.json').write_text(json.dumps(report,indent=2,default=int)+'\n')
    print(json.dumps(dict(cases=cases,surveys=surveys),indent=2,default=int))
if __name__=='__main__':main()
