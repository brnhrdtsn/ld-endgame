"""Exact rational oracle, synthetic and existing real RTL sync traces."""
from fractions import Fraction
from pathlib import Path
import hashlib,json,random

def expected(origin,frame,at,bt,ar,br,good,fg,fr):
    dt=bt-at;dr=br-ar;off=frame*1125-2*at
    bridge=(fg and 15444<=dt<=22308 and 0<=fr*256-ar<=Fraction(1716*40*256*11,270)
            and Fraction(1716*40*256*8,27)<=br-fr*256<=Fraction(1716*40*256*122,270))
    valid=(good and 0<dt<=22308 and dr>0 and (dt<=1716 or bridge)
           and Fraction(98,100)<=Fraction(dr*27,dt*40*256)<=Fraction(102,100)
           and 0<=off<2*dt and 0<=ar//256-origin<2**48)
    if not valid:return 0,False,False
    rf=Fraction(ar-origin*256)+Fraction(dr*off,2*dt)
    pos=(rf*3+87903*256)*4096/2500
    return int(pos),True,dt>1716

def main():
    build=Path('tmp/audio-tbc-mapper');build.mkdir(exist_ok=True)
    rows=[];rng=random.Random(2311);real=0
    def add(origin,frame,at,bt,ar,br,good=True,fg=False,fr=0):
        q,g,e=expected(origin,frame,at,bt,ar,br,good,fg,fr)
        rows.append([origin,frame,at,bt,ar//256,br//256,ar%256,br%256,int(good),int(fg),fr,q>>20,q%(1<<20),int(g),int(e)])
    for i in range(2000):
        origin=rng.choice([0,2**63+123]);at=rng.randrange(10000)*1716
        dt=rng.choice([1716,1716,3432,15444,20592,22308,24024])
        speed=rng.choice([.979,.98,.985,1.,1.015,1.02,1.021])
        ar=(origin+rng.randrange(100000,100000000))*256+rng.randrange(256)
        br=ar+round(dt*40/27*256*speed)
        frame=rng.randrange(max(0,2*at//1125-1),(2*(at+dt))//1125+2)
        add(origin,frame,at,at+dt,ar,br,i%17!=0,True,ar//256+1000)
    for at in [0,(2**63//1125)*1125,2**64-50000]:
        ar=(2**63+100000)*256+255
        for dt in [0,1,1716,3432,15444,20592,22308,24024]:
            for off in [-1,0,1,dt//2,dt,dt+1]:
                frame=max(0,(2*(at+off))//1125)
                add(2**63,frame,at,at+dt,ar,ar+round(dt*40*256/27))
    # Exact rational speed boundaries and arbitrary large RF jumps.
    for dr in [0,1,2**60,2**70]:
        add(0,1,0,1716,100000*256,100000*256+dr)
    survey=json.loads(Path('docs/sync-edge-survey.json').read_text())
    for case in survey['cases']:
        trace=Path(case['directory'])/'survey.txt'
        assert hashlib.sha256(trace.read_bytes()).hexdigest()==case['trace_sha256']
        anchors=[];fields=[];tick=0
        for line in trace.read_text().splitlines():
            f=line.split()
            if f[0]=='FIELD' and int(f[3]):fields.append(int(f[1]))
            if f[0]!='EDGE':continue
            _,_,_,index,phase,g,locked=map(int,f[1:])
            if not(g and locked):continue
            rf=index*256+phase
            if anchors:tick+=round(Fraction((rf-anchors[-1][1])*27,256*1716*40))*1716
            anchors.append((tick,rf))
        for (at,ar),(bt,br) in zip(anchors,anchors[1:]):
            field=next((f for f in fields if ar<=f*256<=br),None)
            for frame in range((2*at+1124)//1125,(2*bt+1124)//1125):
                add(case['start'],frame,at,bt,ar,br,True,field is not None,field or 0);real+=1
    (build/'vectors.txt').write_text('\n'.join(' '.join(map(str,r)) for r in rows)+'\n')
    report=dict(vectors=len(rows),real_trace_requests=real,good=sum(r[-2] for r in rows),estimated=sum(r[-1] for r in rows))
    (build/'vectors.json').write_text(json.dumps(report,indent=2)+'\n');print(report)
if __name__=='__main__':main()
