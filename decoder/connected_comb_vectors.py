"""Exact expected Y/C for the connected post-FM comb top, from captured input."""
import json
from pathlib import Path
import numpy as np
from decoder.fixed_ntsc_comb import separate
from decoder.ntsc_comb import separate as floating


def run():
    root=Path('tmp/early-video'); report=dict(hardware_tested=False,cases=[])
    for name in ('clean','damaged','detail'):
        z=np.load(root/(name+'-tagged.npz')); p=z['pixels']; d=z['descriptors']; x=p[:,:,0]
        good=p[:,:,1].astype(bool); pairs=d[:,6].astype(bool)
        fixed=separate(x,good,pairs); reference=floating(x/4096,good,pairs)
        mask=fixed['valid']; error=abs(fixed['y'][mask]/4096-reference.y[mask])
        assert np.max(error)<.005
        with (root/(name+'.comb')).open('w') as out:
            for k in range(len(p)):
                for j in range(910):
                    out.write(f'{fixed["y"][k,j]} {fixed["c"][k,j]} {int(mask[k,j])} {fixed["weight"][k,j]} '
                              f'{p[k,j,2]:x} {p[k,j,3]} {j} {d[k,0]:x} {d[k,1]:x} {d[k,2]} {d[k,4]} {d[k,3]}\n')
        report['cases'].append(dict(name=name,lines=len(p),pixels=int(len(p)*910),
            fixed_float_max_error_ire=float(np.max(error)),fixed_float_rms_error_ire=float(np.sqrt(np.mean(error**2)))))
    (root/'comb-vectors.json').write_text(json.dumps(report,indent=2)+'\n'); print(json.dumps(report,indent=2))


if __name__=='__main__': run()
