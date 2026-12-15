"""Bounded, reproducible policy tests against captured RTL descriptors."""
from pathlib import Path
from dataclasses import replace
import json,hashlib,random,unittest,gzip
import numpy as np
from decoder.fixed_burst import measure
from decoder.burst_bracket_study import Burst,MIN_POWER,wrap,baseline,recover
R=Path(__file__).resolve().parents[1]

def fixture(n=1,phase=32000):
    return [Burst(10000+i*2542, i in (0,n+1), True, False,
                  wrap(phase+i*32768), 500000000000 if i in (0,n+1) else 0)
            for i in range(n+2)]

class PolicyTests(unittest.TestCase):
    def test_lengths_and_eof(self):
        for n in range(1,10):
            x=fixture(n);out=recover(x)
            self.assertEqual(sum(v['reason']=='bracket' for v in out),n if n<=2 else 0)
            self.assertFalse(any(v['reason']=='bracket' for v in recover(x[:-1])))
            self.assertFalse(any(v['reason']=='bracket' for v in recover(x[1:])))
    def test_boundaries(self):
        for n in [1,2]:
            for delta in [-32768,-513,-512,0,512,513,32767]:
                x=fixture(n);x[-1]=replace(x[-1],phase=wrap(x[-1].phase+delta))
                self.assertEqual(sum(v['reason']=='bracket' for v in recover(x)),n if abs(delta)<=512 else 0)
    def test_guard_positions(self):
        for n in [1,2]:
            for pos in range(1,n+2):
                for mutation in [dict(gap=True),dict(epoch=1),dict(line=0),dict(line=10000),dict(line=1<<64)]:
                    x=fixture(n);x[pos]=replace(x[pos],**mutation)
                    self.assertFalse(any(v['reason']=='bracket' for v in recover(x)))
            for pos in range(n+2):
                x=fixture(n);x[pos]=replace(x[pos],supported=False)
                self.assertFalse(any(v['reason']=='bracket' for v in recover(x)))
            for pos in [0,n+1]:
                x=fixture(n);x[pos]=replace(x[pos],power=MIN_POWER-1)
                self.assertFalse(any(v['reason']=='bracket' for v in recover(x)))
    def test_random_bad_phase_does_not_drive_recovery(self):
        rng=random.Random(419)
        for _ in range(2000):
            n=rng.choice([1,2]);x=fixture(n,rng.randrange(-32768,32768));expected=[b.phase for b in x]
            for i in range(1,n+1):x[i]=replace(x[i],phase=rng.randrange(-32768,32768),power=rng.randrange(1000000000000))
            self.assertEqual([v['phase'] for v in recover(x)],expected)
    def test_measured_and_existing_estimates_unchanged(self):
        rng=random.Random(841);x=[]
        for i in range(20000):
            x.append(Burst(i*2542,rng.random()>.2,rng.random()>.03,rng.random()<.01,
                           wrap(1000+i*32768+rng.randrange(-1000,1001)),500000000000))
        for a,b in zip(baseline(x),recover(x)):
            if a['good']:self.assertEqual(a,b)
    def test_monochrome_and_sustained_loss(self):
        x=[Burst(i*2542,False,True,False,0,0) for i in range(1000)]
        self.assertFalse(any(v['good'] for v in recover(x)))
        x=fixture(1000);self.assertFalse(any(v['reason']=='bracket' for v in recover(x)))

def read_trace(p):
    rows=[];expected=[]
    for line in p.read_text().splitlines():
        if not line.startswith('PHASE '):continue
        v=list(map(int,line.split()[1:]));rows.append(Burst(v[0],bool(v[1]),bool(v[2]),bool(v[3]),v[4],v[5]));expected.append(v)
    return rows,expected

def study():
    sources=['tmp/ninja-recovery4096/events1.txt','tmp/ninja-next-band/events1.txt']+[f'tmp/ninja-band-survey/frame{f}/events1.txt' for f in [353,899,926,971]]
    targets={173665321,173089797,172951257,172928214,173063510,173889604}
    results=[]
    for name in sources:
        p=R/name;rows,trace=read_trace(p);old=baseline(rows);new=recover(rows)
        for b,t in zip(old,trace):
            assert b['estimated']==bool(t[9]),(name,t[0])
        changes=[dict(line=r.line,old=a,new=b,target=r.line in targets) for r,a,b in zip(rows,old,new) if a!=b]
        assert all(not a['good'] or a==b for a,b in zip(old,new))
        results.append(dict(source=name,sha256=hashlib.sha256(p.read_bytes()).hexdigest(),records=len(rows),changes=changes,baseline_estimates=sum(v['estimated'] for v in old),added=len(changes)))
    found={v['line'] for result in results for v in result['changes'] if v['target']};assert found==targets,(found,targets)
    # Descriptor-level false-endpoint stress: not waveform/noise-immunity proof.
    rng=random.Random(399);accepted=0
    for _ in range(10000):
        x=fixture();x[-1]=replace(x[-1],phase=rng.randrange(-32768,32768));accepted+=recover(x)[1]['reason']=='bracket'
    waveform=[]
    rng=np.random.default_rng(1904)
    for kind in ['white_noise','missing_burst','colour_with_short_dropout','phase_step']:
        rows=[]
        for i in range(2000):
            phase=.4+i*np.pi+(np.pi/2 if kind=='phase_step' and i>=1000 else 0)
            amplitude=0 if kind in ['white_noise','missing_burst'] or (kind=='colour_with_short_dropout' and i%20 in [8,9]) else 20
            noise=12 if kind=='white_noise' else .2
            values=np.rint((7+amplitude*np.sin(np.arange(20)*np.pi/2+phase)+rng.normal(0,noise,20))*4096).astype(np.int64)
            m=measure(values);rows.append(Burst(i*2542,m['good'],True,False,m['phase'],m['power']))
        out=recover(rows);added=sum(v['reason']=='bracket' for v in out)
        if kind in ['white_noise','missing_burst']:assert not any(v['good'] for v in out)
        if kind=='phase_step':assert out==baseline(rows)
        if kind=='colour_with_short_dropout':assert added==200
        waveform.append(dict(kind=kind,lines=len(rows),raw_good=sum(b.measured for b in rows),added=added))
    clean=[]
    for name in ['tmp/phase-video/ninja/tbc1.txt.gz','tmp/phase-video/lightyears/tbc1.txt.gz']:
        p=R/name
        with gzip.open(p,'rt') as f:a=np.loadtxt(f,dtype=np.int64)
        rows=[]
        for line in np.unique(a[:,0]):
            v=a[a[:,0]==line];v=v[np.argsort(v[:,1])]
            if len(v)<104 or not np.array_equal(v[:104,1],np.arange(104)):continue
            m=measure(v[84:104,2],v[84:104,3].astype(bool));rows.append(Burst(int(line),m['good'],bool(v[84:104,3].all()),False,m['phase'],m['power']))
        old=baseline(rows);new=recover(rows)
        assert all(not a['good'] or a==b for a,b in zip(old,new))
        clean.append(dict(source=name,records=len(rows),added=sum(a!=b for a,b in zip(old,new)),sha256=hashlib.sha256(p.read_bytes()).hexdigest(),caveat='Reconstructed from TBC samples; original discontinuity flags unavailable.'))
    result=dict(waveform_tests=waveform,clean_tbc_checks=clean,status='OFFLINE_POLICY_PASS',real=results,targets_recovered=sorted(found),random_raw_good_endpoint_trials=10000,random_raw_good_endpoint_accepts=accepted,limitations='Descriptor-only; false raw-good coherent endpoints can pass. No RTL/pixel render/full RF simulation or fit. Existing one-line baseline estimates retained. Short monochrome intervals bracketed by compatible colour are indistinguishable from dropout.')
    (R/'docs/burst-bracket-study.json').write_text(json.dumps(result,indent=2)+'\n');print(json.dumps(result,indent=2))

if __name__=='__main__':
    suite=unittest.defaultTestLoader.loadTestsFromTestCase(PolicyTests)
    assert unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful()
    study()
