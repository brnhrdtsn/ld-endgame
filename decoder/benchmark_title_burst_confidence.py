"""Offline ablation of reference-inspired burst confidence gates, not ld-decode execution."""
import gzip,json,sys
from pathlib import Path
import numpy as np
sys.path.insert(0,str(Path.cwd()))
from decoder.fixed_burst import measure,wrap
Q=np.array(json.loads(Path('tmp/title-wave/offline-burst-filter.json').read_text())['q17_coefficients'],dtype=np.int64)
FS=40e6; FSC=315e6/88; FIELD_BOUND=2*FSC/FS*65536

def inspect(x,valid=None):
    if valid is None:valid=np.ones(len(x),bool)
    support=np.convolve((~valid).astype(int),(Q!=0).astype(int),'same')==0
    y=(np.convolve(x,Q,'same')+65536)>>17
    raw=measure(x[84:104],valid[84:104]);f=measure(y[84:104],support[84:104])
    w=x[84:104].astype(float)/4096
    return raw,f,bool(np.max(abs(w-w.mean()))<=30)

def halfwrap(x):return (x+16384)%32768-16384

def tally(rows,known_phase=None):
    phases=np.array([f['phase'] for r,f,p in rows])
    # Circular centre then median of unwrapped modulo-half-cycle phase.
    centre=np.angle(np.mean(np.exp(1j*phases*4*np.pi/65536)))*65536/(4*np.pi)
    centre+=np.median(halfwrap(phases-centre))
    counts=dict(raw=0,filtered=0,peak=0,peak_field=0,peak_locked_512=0,peak_locked_2048=0)
    for r,f,p in rows:
        counts['raw']+=int(r['good']);counts['filtered']+=int(f['good'])
        good=f['good'] and p;counts['peak']+=int(good)
        counts['peak_field']+=int(good and abs(halfwrap(f['phase']-centre))<=FIELD_BOUND)
        if known_phase is not None:
            for bound in [512,2048]:counts['peak_locked_'+str(bound)]+=int(good and abs(wrap(f['phase']-known_phase))<=bound)
    return counts
out={'caveats':['Reference-inspired common-window ablation, NOT actual ld-decode detector or complete fallback.','Field-centre proxy uses modulo-half-cycle phase across cached lines, not exact reference field membership.','Known-phase gates assume an established lock; they do not qualify acquisition.'],'field_bound_degrees':FIELD_BOUND*360/65536,'real':[],'synthetic':[]}
for name in ['tmp/title-wave/tbc1.txt','tmp/title-preview/full/tbc1.txt.gz','tmp/title-preview/prior-full/tbc1.txt.gz','tmp/phase-video/ninja/tbc1.txt.gz','tmp/phase-video/lightyears/tbc1.txt.gz']:
    p=Path(name)
    with (gzip.open(p,'rt') if p.suffix=='.gz' else p.open()) as f:a=np.loadtxt(f,dtype=np.int64)
    rows=[];recoveries=[]
    for line in np.unique(a[:,0]):
        v=a[a[:,0]==line];v=v[np.argsort(v[:,1])]
        if len(v)<119 or not np.array_equal(v[:119,1],np.arange(119)):continue
        r,b,peak=inspect(v[:,2],v[:,3].astype(bool));rows.append((r,b,peak))
        if b['good'] and not r['good']:recoveries.append({'line':int(line),'passes_peak':peak})
    counts=tally(rows);counts.pop('peak_locked_512');counts.pop('peak_locked_2048')
    out['real'].append(dict(source=name,records=len(rows),counts=counts,recoveries=recoveries))
n=np.arange(188)
for seed in [1101,1102,1103,1104]:
    for kind in ['noise','finite_clean','finite_noisy','phase_jump']:
        rng=np.random.default_rng(seed);rows=[]
        for k in range(1000):
            angle=n*np.pi/2+.4
            if kind=='phase_jump':angle=angle+np.where(n>=94,np.pi/2,0)
            envelope=((n>=76)&(n<112)).astype(float)
            signal=0 if kind=='noise' else 20*envelope*np.sin(angle)
            noise=rng.normal(0,12 if kind=='noise' else 3 if kind=='finite_noisy' else 0,len(n))
            x=np.rint((7+signal+noise)*4096).astype(np.int64)
            rows.append(inspect(x))
        out['synthetic'].append(dict(seed=seed,kind=kind,cases=len(rows),counts=tally(rows,round(.4*65536/(2*np.pi)))))
Path('docs/title-burst-confidence.json').write_text(json.dumps(out,indent=2)+'\n')
print(json.dumps(out,indent=2))
