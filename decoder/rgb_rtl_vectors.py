import json
from pathlib import Path
import numpy as np
from decoder.fixed_ntsc_rgb import decode
from decoder.ntsc_rgb_fixture import bars


def run():
    dest=Path('tmp/rgb-rtl');dest.mkdir(parents=True,exist_ok=True)
    lines=[]
    for path in sorted(Path('tmp/fixed-rgb').glob('*.npz')):
        z=np.load(path);setup='7.5' in path.name
        for k in np.linspace(0,len(z['y'])-1,min(8,len(z['y'])),dtype=int):
            lines.append((setup,{key:z[key][k] for key in z.files}))
    f=bars(count=6);x=np.floor(f['composite']*4096+.5).astype(np.int64)
    good=np.ones(x.shape,bool);good[1,200]=False;x[2,84:104]=0
    y=np.floor(f['y']*4096+.5).astype(np.int64);c=np.floor(f['c']*4096+.5).astype(np.int64)
    y[3]=-(1<<31);y[4]=(1<<31)-1
    c[3]=np.array([-(1<<31),0,(1<<31)-1,0]*228)[:910];c[4]=-c[3]-1
    r=decode(y,c,x,good)
    for k in range(6):
        lines.append((True,dict(y=y[k],c=c[k],in_valid=good[k],rgb=r['rgb'][k],out_valid=r['valid'][k],phase=r['phase'][k],burst_good=r['burst_good'][k])))
    with (dest/'input.txt').open('w') as inp,(dest/'expected.txt').open('w') as out:
        for n,(setup,z) in enumerate(lines):
            line=(1<<63)+n*2542;field=1<<63;slot=n%240+21;parity=n%2;known=n%7!=0
            inp.write(f'{int(setup)} {line:x} {field:x} {slot} {int(known)} {parity} {z["phase"]} {int(z["burst_good"])}\n')
            for j in range(910):
                source=line+j*3;frac=j%256
                inp.write(f'{z["y"][j]} {z["c"][j]} {int(z["in_valid"][j])} {source:x} {frac}\n')
                rr,gg,bb=z['rgb'][j]
                out.write(f'{rr} {gg} {bb} {int(z["out_valid"][j])} {int(z["in_valid"][j])} {source:x} {frac} {j} {line:x} {field:x} {slot} {int(known)} {parity}\n')
    report=dict(lines=len(lines),pixels=len(lines)*910)
    (dest/'report.json').write_text(json.dumps(report,indent=2)+'\n');print(report)


if __name__=='__main__':run()
