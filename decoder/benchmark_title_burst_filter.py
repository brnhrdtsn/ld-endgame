from pathlib import Path
import json,gzip,sys
import numpy as np
sys.path.insert(0,str(Path.cwd()))
from decoder.fixed_burst import measure,wrap
q=np.array(json.loads(Path('tmp/title-wave/offline-burst-filter.json').read_text())['q17_coefficients'],dtype=np.int64)
def filt(x): return (np.convolve(x,q,'same')+65536)>>17
def result(x,g=None):
    if g is None:g=np.ones(len(x),bool)
    support=np.convolve((~g).astype(int),(q!=0).astype(int),'same')==0
    a=measure(x[84:104],g[84:104]);b=measure(filt(x)[84:104],support[84:104])
    return a,b
out={'real':[],'synthetic':{}}
for name in ['tmp/title-wave/tbc1.txt','tmp/title-preview/full/tbc1.txt.gz','tmp/title-preview/prior-full/tbc1.txt.gz','tmp/phase-video/ninja/tbc1.txt.gz','tmp/phase-video/lightyears/tbc1.txt.gz']:
    p=Path(name)
    if not p.exists():continue
    with (gzip.open(p,'rt') if p.suffix=='.gz' else p.open()) as f: a=np.loadtxt(f,dtype=np.int64)
    if not a.size:continue
    stats={'source':name,'lines':0,'raw_good':0,'filtered_good':0,'lost':[],'recovered':[],'phase_changes_deg':[]}
    for line in np.unique(a[:,0]):
        v=a[a[:,0]==line];v=v[np.argsort(v[:,1])]
        if len(v)<119 or not np.array_equal(v[:119,1],np.arange(119)):continue
        r,b=result(v[:,2],v[:,3].astype(bool));stats['lines']+=1
        stats['raw_good']+=int(r['good']);stats['filtered_good']+=int(b['good'])
        if r['good'] and not b['good']:stats['lost'].append(int(line))
        if b['good'] and not r['good']:stats['recovered'].append(int(line))
        if r['good'] and b['good']:stats['phase_changes_deg'].append(abs(wrap(b['phase']-r['phase']))*360/65536)
    phase=stats.pop('phase_changes_deg');stats['phase_change_max_deg']=max(phase,default=0);stats['phase_change_median_deg']=float(np.median(phase)) if phase else 0
    out['real'].append(stats)
n=np.arange(188);rng=np.random.default_rng(1101)
def quant(x):return np.rint(x*4096).astype(np.int64)
for kind in ['clean','weak','absent','noise_only','phase_jump']:
    passed=[0,0];errors=[]
    for k in range(360):
        ph=k*np.pi/180
        amplitude=4 if kind=='weak' else 0 if kind in ['absent','noise_only'] else 20
        angle=n*np.pi/2+ph
        if kind=='phase_jump':angle=angle+np.where(n>=94,np.pi/2,0)
        x=quant(7+amplitude*np.sin(angle)+(rng.normal(0,12,len(n)) if kind=='noise_only' else 0))
        r,b=result(x);passed[0]+=r['good'];passed[1]+=b['good']
        if kind=='clean':errors.append(abs(wrap(b['phase']-round(ph*65536/(2*np.pi))))*360/65536)
    out['synthetic'][kind]={'cases':360,'raw_accept':passed[0],'filtered_accept':passed[1],'max_clean_phase_error_deg':max(errors,default=None)}
x=quant(20*np.sin(n*np.pi/2+.4));rejected=0
for i in np.flatnonzero(np.convolve(np.r_[np.zeros(84),np.ones(20),np.zeros(84)],(q!=0).astype(int),'same')):
    g=np.ones(len(n),bool);g[i]=False;rejected+=not result(x,g)[1]['good']
out['synthetic']['invalid_support']={'rejected':rejected}
Path('tmp/title-wave/qualification.json').write_text(json.dumps(out,indent=2)+'\n');print(json.dumps(out,indent=2))
