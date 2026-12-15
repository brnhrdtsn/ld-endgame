"""Sequence study: preserve raw measured output; qualify only one-line recovery."""
import gzip,json,sys
from pathlib import Path
import numpy as np
sys.path.insert(0,str(Path.cwd()))
from decoder.fixed_burst import measure,wrap
Q=np.array(json.loads(Path('tmp/title-wave/offline-burst-filter.json').read_text())['q17_coefficients'],dtype=np.int64)
def measurements(x,g=None):
    if g is None:g=np.ones(len(x),bool)
    support=np.convolve((~g).astype(int),(Q!=0).astype(int),'same')==0
    y=(np.convolve(x,Q,'same')+65536)>>17
    return measure(x[84:104],g[84:104]),measure(y[84:104],support[84:104]),bool(np.all(support[84:104]))
class Recovery:
    def __init__(self,filtered):self.filtered=filtered;self.stable=0;self.last=None;self.line=None
    def step(self,r,f,supported,line,gap=False):
        adjacent=self.line is not None and 2422<=line-self.line<=2662
        predicted=wrap(self.last+32768) if self.last is not None else 0
        error=wrap(r['phase']-predicted)
        phase=f['phase'] if self.filtered else r['phase']
        eligible=(not r['good'] and supported and r['power']>=107374182400 and (f['good'] or not self.filtered))
        estimated=bool(eligible and not gap and adjacent and self.stable==2 and abs(wrap(phase-predicted))<=2048)
        if r['good']:
            self.stable=2 if not gap and adjacent and abs(error)<=512 and self.stable else 1
        else:self.stable=0
        self.last=r['phase'];self.line=line
        return bool(r['good'] or estimated),estimated,predicted if estimated else r['phase']
report={'policy':'Raw measured output unchanged; two stable raw measurements within512 codes qualify at most one predicted-phase recovery. Filtered recovery also requires filtered quality, full FIR support, raw power and phase within2048 of prediction. Every raw failure consumes history.','real':[],'sequences':[]}
for name in ['tmp/title-wave/tbc1.txt','tmp/title-preview/full/tbc1.txt.gz','tmp/title-preview/prior-full/tbc1.txt.gz','tmp/phase-video/ninja/tbc1.txt.gz','tmp/phase-video/lightyears/tbc1.txt.gz']:
    p=Path(name)
    with (gzip.open(p,'rt') if p.suffix=='.gz' else p.open()) as f:a=np.loadtxt(f,dtype=np.int64)
    engines=[Recovery(False),Recovery(True)];counts=[0,0];events=[];raw=0;total=0
    for line in np.unique(a[:,0]):
        v=a[a[:,0]==line];v=v[np.argsort(v[:,1])]
        if len(v)<119 or not np.array_equal(v[:119,1],np.arange(119)):continue
        r,f,s=measurements(v[:,2],v[:,3].astype(bool));raw+=r['good'];total+=1
        vals=[e.step(r,f,s,int(line)) for e in engines]
        for i,z in enumerate(vals):counts[i]+=z[1]
        if any(z[1] for z in vals):events.append(dict(line=int(line),fallback=vals[0][1],filtered=vals[1][1]))
    report['real'].append(dict(source=name,records=total,raw=int(raw),fallback_recovered=counts[0],filtered_recovered=counts[1],events=events))
n=np.arange(188)
for seed in [1101,1102,1103,1104]:
    for kind in ['noise_acquisition','noise_after_lock','absent_after_lock','jump_after_lock','noisy_colour']:
        rng=np.random.default_rng(seed);engines=[Recovery(False),Recovery(True)];raw=0;est=[0,0];accepted=[0,0];maxrun=[0,0];run=[0,0]
        for k in range(2000):
            phase=.4+(k%2)*np.pi
            pre=k<4 and kind!='noise_acquisition'
            if kind=='jump_after_lock' and not pre:phase+=np.pi/2
            amp=20 if pre or kind in ['jump_after_lock','noisy_colour'] else 0
            noise=0 if pre else 12 if 'noise' in kind else 3 if kind=='noisy_colour' else 0
            x=np.rint((7+amp*((n>=76)&(n<112))*np.sin(n*np.pi/2+phase)+rng.normal(0,noise,len(n)))*4096).astype(np.int64)
            r,f,s=measurements(x);raw+=int(r['good'])
            for i,e in enumerate(engines):
                good,estimate,phaseout=e.step(r,f,s,k*2545)
                accepted[i]+=good;est[i]+=estimate;run[i]=run[i]+1 if estimate else 0;maxrun[i]=max(maxrun[i],run[i])
        assert max(maxrun)<=1
        if kind in ['noise_acquisition','noise_after_lock','absent_after_lock']:assert accepted==([0,0] if kind=='noise_acquisition' else [4,4])
        report['sequences'].append(dict(seed=seed,kind=kind,lines=2000,raw=raw,accepted=accepted,estimated=est,max_consecutive_estimates=maxrun))
# Explicit history consumption, gap, backwards/duplicate, invalid support, reset and reacquisition.
r={'good':True,'power':400000000000,'phase':1000};bad={'good':False,'power':400000000000,'phase':2402};f=dict(bad,good=True,phase=1360)
checks=0
for filtered in [False,True]:
    for mode in ['normal','gap','duplicate','backwards','unsupported','reset']:
        e=Recovery(filtered);e.step(r,r,True,10000);rr=dict(r,phase=wrap(1000+32768));e.step(rr,rr,True,12545)
        if mode=='reset':e=Recovery(filtered)
        line=12545 if mode=='duplicate' else 10000 if mode=='backwards' else 15090
        z=e.step(bad,f,mode!='unsupported',line,mode=='gap');assert z[1]==(mode=='normal');checks+=1
        assert not e.step(bad,f,True,line+2545)[1];checks+=1
# Independent first-bad-line trials: long noise tails alone barely exercise recovery.
trials=[]
for seed in [2101,2102,2103,2104]:
    rng=np.random.default_rng(seed);false=[0,0]
    for k in range(1000):
        x=np.rint((7+rng.normal(0,12,len(n)))*4096).astype(np.int64)
        nr,nf,ns=measurements(x)
        for i,filtered in enumerate([False,True]):
            e=Recovery(filtered);e.step(r,r,True,10000);e.step(rr,rr,True,12545)
            false[i]+=int(e.step(nr,nf,ns,15090)[0])
    trials.append(dict(seed=seed,cases=1000,accepted_noise_after_stable_pair=false))
report['independent_dropout_trials']=trials
report['directed_checks']=checks
Path('docs/title-burst-sequence.json').write_text(json.dumps(report,indent=2)+'\n')
print(json.dumps({'real':report['real'],'directed_checks':checks,'sequences':report['sequences']},indent=2))
