import json
from pathlib import Path
import numpy as np
from decoder.fixed_ntsc_comb import separate
from decoder.fixed_ntsc_rgb import decode


def run():
    dest=Path('tmp/early-video');report=dict(hardware_tested=False,cases=[])
    for name in ('clean','damaged','detail'):
        z=np.load(dest/(name+'-tagged.npz'));p=z['pixels'];d=z['descriptors'];x=p[:,:,0]
        comb=separate(x,p[:,:,1].astype(bool),d[:,6].astype(bool))
        r=decode(comb['y'],comb['c'],x,comb['valid'])
        with (dest/(name+'.rgb')).open('w') as out:
            for k in range(len(p)):
                for j in range(910):
                    rr,gg,bb=r['rgb'][k,j]
                    out.write(f'{rr} {gg} {bb} {int(r["valid"][k,j])} {int(comb["valid"][k,j])} {p[k,j,2]:x} {p[k,j,3]} {j} {d[k,0]:x} {d[k,1]:x} {d[k,2]} {d[k,4]} {d[k,3]}\n')
        report['cases'].append(dict(name=name,lines=len(p),pixels=len(p)*910))
    (dest/'rgb-vectors.json').write_text(json.dumps(report,indent=2)+'\n');print(report)


if __name__=='__main__':run()
