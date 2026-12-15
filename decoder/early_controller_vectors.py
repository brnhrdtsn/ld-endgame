"""Independent coordinate vectors for the isolated early-pilot RTL controller."""
from pathlib import Path
import json
from decoder.fixed_line_tbc import coordinates
from decoder.fixed_corrected_tbc import source_shift


def run(high_index=False):
    dest=Path('tmp/early-controller'); dest.mkdir(parents=True,exist_ok=True)
    edge=((1<<(63 if high_index else 32))-5000)*256+31; previous=None; rows=[]; events=[]
    intervals=[650809,620032,681472,650900,650700,650809]
    for k in range(24):
        duration=650809 if previous is None else edge-previous['edge']
        phase=[0,32767,-32768,8192,-8192,1,-1,4000][k%8]
        state=[0,1,2,2,2,3,2,2][k%8]; restart=k in (2,10,18)
        shift=source_shift(duration,phase if state in (2,3) else 0)
        raw=coordinates(edge,edge+duration)
        pos=[p+shift for p in raw]; anchor=pos[93]+pos[94]
        events.append((edge//256,edge%256,phase,state,int(restart)))
        for j in range(84,104):
            p=raw[j]; rows.append((1,0,edge//256,edge%256,j,p//256-47,p%256,0,0,int(k==0)))
        if previous is not None:
            span=anchor-previous['anchor']
            slope=state==previous['state']==2 and not restart and 2*2422*256<=span<=2*2662*256
            for j in range(910):
                p=((1820*previous['anchor']+(2*j-187)*span+1820)//3640
                   if slope else previous['pos'][j])
                rows.append((0,int(slope),previous['edge']//256,previous['edge']%256,j,
                             p//256-47,p%256,previous['state'],int(previous['restart']),int(k==1)))
        previous=dict(edge=edge,pos=pos,anchor=anchor,state=state,restart=restart)
        edge+=intervals[k%len(intervals)]
    for name,data in [('events',events),('expected',rows)]:
        (dest/(name+'.txt')).write_text(''.join(' '.join(map(str,row))+'\n' for row in data))
    (dest/'vectors.json').write_text(json.dumps(dict(events=len(events),requests=len(rows)),indent=2)+'\n')
    print(f'Generated {len(rows)} independent requests for {len(events)} pilots')


if __name__=='__main__':
    import argparse
    parser=argparse.ArgumentParser(); parser.add_argument('--high-index',action='store_true')
    run(parser.parse_args().high_index)
