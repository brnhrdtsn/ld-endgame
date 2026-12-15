"""Check actual RTL event traces against an independent completed-line oracle."""
import json
from pathlib import Path
from collections import deque
import numpy as np
from decoder.ntsc_metadata import Metadata


def check(name):
    root=Path('tmp/early-video'); m=Metadata(); active=[]; pending=deque(); complete=[]; desc=[]
    fields=[]; aborts=0; expected_aborts=0; cancelled=0; field_snapshot=[]
    for text in (root/(name+'.trace')).read_text().splitlines():
        row=text.split(); kind=row[0]
        if kind=='C':
            if active: expected_aborts+=1; cancelled+=len(active)
            active=[]; m.cancel()
        elif kind=='F':
            event=(int(row[1],16),int(row[2]),bool(int(row[3])))
            fields.append(event); m.field(*event)
        elif kind=='P':
            p=[int(v,16) if j in (2,5) else int(v) for j,v in enumerate(row[1:])]
            if p[4]==0:
                assert not active,'unannounced partial-line replacement'
                field_snapshot=m.fields.copy()
            assert p[4]==len(active),'missing/reordered pixel'
            active.append(p)
            if p[4]==909:
                a=np.array(active,dtype=np.int64); first=active[0]
                assert np.all(a[:,5:]==a[0,5:]),'changing line metadata'
                live=m.fields; m.fields=field_snapshot
                d=m.line(first[5],bool(np.all(a[:,1])),first[7],bool(first[6]),bool(first[8]),bool(first[9]))
                m.fields=live
                values=[d.line,d.field,d.slot,d.parity,int(d.known),int(d.good),int(d.pair)]
                pending.append(values); complete.append(a); desc.append(values); active=[]
        elif kind=='D':
            actual=[int(v,16) if j<2 else int(v) for j,v in enumerate(row[1:])]
            assert pending and actual==pending.popleft(),('descriptor mismatch',actual)
        elif kind=='A': aborts+=1
        else: raise AssertionError(kind)
    assert not pending and not active
    assert aborts==expected_aborts,(aborts,expected_aborts)
    pixels=np.array(complete); descriptors=np.array(desc,dtype=np.int64)
    np.savez_compressed(root/(name+'-tagged.npz'),pixels=pixels,descriptors=descriptors,fields=np.array(fields))
    return dict(name=name,complete_lines=len(desc),pixels=int(pixels.shape[0]*910),
                known_lines=int(descriptors[:,4].sum()),eligible_pairs=int(descriptors[:,6].sum()),
                aborted_lines=aborts,cancelled_partial_pixels=cancelled,fields=len(fields))


def run():
    report=dict(hardware_tested=False,cases=[check(n) for n in ('clean','damaged')])
    Path('tmp/early-video/metadata-audit.json').write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps(report,indent=2))


if __name__=='__main__': run()
