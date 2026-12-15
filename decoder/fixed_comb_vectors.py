"""Fixed comb vectors from ideal truth and actual completed RTL lines."""
import json
from pathlib import Path
import numpy as np
from decoder.benchmark_ntsc_comb import ideal_cases
from decoder.fixed_ntsc_comb import separate,coefficients


def run():
    dest=Path('tmp/fixed-comb'); dest.mkdir(parents=True,exist_ok=True)
    records=[]; checks=[]; next_line=1<<34
    for name,f in ideal_cases():
        for mode in range(3):
            for k in range(len(f['composite'])):
                x=np.floor(f['composite'][k]*4096+.5).astype(np.int64)
                index=next_line; next_line+=2542
                source=index+np.arange(910)*2542//910
                records.append((mode,index,1<<34,k+10,1,0,bool(f['pairs'][k]),x,f['valid'][k],source,np.arange(910)%256))
    for name in ('clean','damaged','detail'):
        z=np.load('tmp/early-video/'+name+'-tagged.npz'); p=z['pixels']; d=z['descriptors']
        selected=np.flatnonzero(d[:,4] & (d[:,2]>=21))[:24]
        for mode in range(3):
            for i,k in enumerate(selected):
                records.append((mode,int(d[k,0]),int(d[k,1]),int(d[k,2]),int(d[k,4]),int(d[k,3]),bool(d[k,6]) and i!=0,
                                p[k,:,0],p[k,:,1].astype(bool),p[k,:,2],p[k,:,3]))
    # Deliberately invalid support with falsely asserted pair flags: internal
    # whole-line checks must still prohibit combining this and the next line.
    for k in range(3):
        good=np.ones(910,bool)
        if k==1: good[200]=False
        index=next_line; next_line+=2542
        records.append((2,index,1<<34,k+20,1,0,k!=0,np.full(910,50*4096),good,index+np.arange(910)*2542//910,np.zeros(910,np.int64)))
    # Signed rails and full-scale alternating input exercise accumulator width,
    # negative rounding and the adaptive product beyond normal IRE levels.
    rails=[np.full(910,-(1<<23)),np.full(910,(1<<23)-1),
           np.where(np.arange(910)%4<2,-(1<<23),(1<<23)-1)]
    for mode in range(3):
        for k,values in enumerate(rails):
            index=next_line; next_line+=2542
            records.append((mode,index,1<<34,k+30,1,0,k!=0,values,np.ones(910,bool),
                            index+np.arange(910)*2542//910,np.zeros(910,np.int64)))
    x=np.array([r[7] for r in records]); good=np.array([r[8] for r in records]); pairs=np.array([r[6] for r in records])
    outputs=[separate(x,good,pairs,mode) for mode in range(3)]
    with (dest/'input.txt').open('w') as inp,(dest/'expected.txt').open('w') as out:
        for n,r in enumerate(records):
            mode,line,field,slot,known,parity,pair,values,g,indices,phases=r
            inp.write(f'{mode} {line:x} {field:x} {slot} {known} {parity} {int(pair)} {int(g.all())}\n')
            result=outputs[mode]
            for j in range(910):
                inp.write(f'{values[j]} {int(g[j])} {indices[j]:x} {phases[j]}\n')
                out.write(f'{result["y"][n,j]} {result["c"][n,j]} {int(result["valid"][n,j])} {result["weight"][n,j]} '
                          f'{indices[j]:x} {phases[j]} {j} {line:x} {field:x} {slot} {known} {parity}\n')
    report=dict(lines=len(records),pixels=len(records)*910,coefficient_fraction_bits=17,weight_fraction_bits=12)
    (dest/'report.json').write_text(json.dumps(report,indent=2)+'\n'); print(report)


if __name__=='__main__': run()
