"""Exact rational inverse-anchor vectors, including hash-checked real traces."""
from fractions import Fraction
from pathlib import Path
import hashlib,json,random

def main():
    out=Path('tmp/audio-av-output');out.mkdir(exist_ok=True)
    rows=[]
    def add(a,b,at,bt,f,q=1):
        good=bool(q and 0<bt-at<=22308 and 0<b-a<2**24 and a<=f*256<=b)
        value=Fraction(2*(at*(b-a)+(f*256-a)*(bt-at)),1125*(b-a)) if good else Fraction(0)
        answer=(2*value.numerator+value.denominator)//(2*value.denominator)
        dt=bt-at;dr=b-a;before=f*256-a;after=b-f*256
        bridge=(15444<=dt<=22308 and before<2**24 and after<2**24 and
                before*270<=193290240 and after*27>=140574720 and after*270<=2143764480)
        policy=bool(good and (dt<=1716 or bridge) and dt*980*1024<=dr*2700<=dt*1020*1024)
        rows.append((f,a//256,a%256,b//256,b%256,at,bt,q,int(good),int(policy),answer))
    rng=random.Random(429)
    for _ in range(1500):
        at=rng.randrange(2**60);dt=1716*rng.randrange(1,14)
        a=rng.randrange(2**63)*256+rng.randrange(256)
        dr=round(dt*40*256/27*rng.uniform(.98,1.02));b=a+dr
        f=rng.randrange((a+255)//256,b//256+1)
        add(a,b,at,at+dt,f)
    for q in (0,1):
        for dt,dr,offset in [(1716,650809,0),(1716,650809,2542),(0,650809,0),
                             (22309,650809,0),(1716,2**24,0),(1716,650809,-1),(1716,650809,3000)]:
            add(256000,256000+dr,0,dt,1000+offset,q)
    real=0
    for case in json.loads(Path('docs/sync-edge-survey.json').read_text())['cases']:
        trace=Path(case['directory'])/'survey.txt'
        assert hashlib.sha256(trace.read_bytes()).hexdigest()==case['trace_sha256']
        edges=[];fields=[]
        for line in trace.read_text().splitlines():
            f=line.split()
            if f[0]=='FIELD' and int(f[3]):fields.append(int(f[1]))
            if f[0]=='EDGE' and int(f[6]) and int(f[7]):edges.append(int(f[4])*256+int(f[5]))
        tick=0
        for a,b in zip(edges,edges[1:]):
            end=tick+round(Fraction((b-a)*27,1716*40*256))*1716
            for field in fields:
                if a<=field*256<=b:add(a,b,tick,end,field);real+=1
            tick=end
    (out/'vectors.txt').write_text('\n'.join(' '.join(map(str,r)) for r in rows)+'\n')
    print(f'{len(rows)} exact inverse-map vectors, {real} real field coordinates')
if __name__=='__main__':main()
