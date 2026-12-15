"""Integer burst measurement/lock oracle; corrections are not applied to video."""
import json
from pathlib import Path
import numpy as np

ANGLES=(8192,4836,2555,1297,651,326,163,81,41,20,10,5,3,1,1,0)
UNLOCKED, ACQUIRING, MEASURED, HOLDOVER = range(4)


def wrap(value):
    return (int(value)+32768)%65536-32768


def cordic(i,q):
    x,y,z=int(i),int(q),0
    if x<0: x,y,z=-x,-y,-32768
    for shift,angle in enumerate(ANGLES):
        if y>=0: x,y,z=x+(y>>shift),y-(x>>shift),wrap(z+angle)
        else: x,y,z=x-(y>>shift),y+(x>>shift),wrap(z-angle)
    return z


def measure(samples,good=None):
    values=np.asarray(samples)
    if values.shape!=(20,) or not np.issubdtype(values.dtype,np.integer):
        raise ValueError('expected twenty integer Q12 samples')
    if np.any(values < -(1<<23)) or np.any(values >= 1<<23): raise ValueError('sample range')
    values=values.astype(np.int64)
    if good is None: good=np.ones(20,bool)
    good=np.asarray(good,bool)
    if good.shape!=(20,): raise ValueError('validity shape')
    i=int(values[1::4].sum()-values[3::4].sum())
    q=int(values[0::4].sum()-values[2::4].sum())
    dc=int(values.sum()); energy=int(values@values); power=i*i+q*q
    usable=bool(np.all(good) and power >= (8*4096*10)**2 and 80*energy <= 9*power+4*dc*dc)
    return dict(phase=cordic(i,q),good=usable,power=power)


class Lock:
    """Preserve a phase origin through weak bursts when line continuity is known."""
    def __init__(self): self.reset()

    def reset(self):
        self.reference=None; self.locked=False; self.flip=0; self.missing=0
        self.count=0; self.anchor=0; self.previous=0; self.total=0
        self.pending_new=False; self.last=0

    def update(self,phase,good,discontinuous=False):
        if discontinuous: self.reset()
        phase=wrap(phase-32768*self.flip); self.flip^=1
        if not good:
            self.count=0; self.missing=min(3,self.missing+1)
            if self.locked and self.missing<=2: return self.last,HOLDOVER,False
            self.locked=False
            return 0,UNLOCKED,False
        self.missing=0
        new=self.reference is None or abs(wrap(phase-self.reference))>8192
        if self.locked and not new:
            self.last=wrap(self.reference-phase)
            return self.last,MEASURED,False
        self.locked=False
        if not self.count or new!=self.pending_new or abs(wrap(phase-self.previous))>8192:
            self.anchor=self.previous=phase; self.total=0; self.count=1; self.pending_new=new
            return 0,ACQUIRING,False
        self.total+=wrap(phase-self.anchor); self.previous=phase; self.count+=1
        if self.count<3: return 0,ACQUIRING,False
        if new:
            # Truncate toward zero, matching signed constant division in RTL.
            mean=abs(self.total)//3 * (-1 if self.total<0 else 1)
            self.reference=wrap(self.anchor+mean)
        self.locked=True; self.count=0; self.last=wrap(self.reference-phase)
        return self.last,MEASURED,bool(new)


def run():
    destination=Path('tmp/burst-tracker-vectors'); destination.mkdir(parents=True,exist_ok=True)
    rng=np.random.default_rng(20261014)
    rows=[]
    # Dense phase coverage, DC, weak/noisy/invalid burst and recovery/phase steps.
    for k in range(360):
        phase=np.deg2rad(k-180)
        y=np.floor((7+20*np.sin(np.arange(20)*np.pi/2+phase))*4096+.5).astype(np.int64)
        rows.append((y,np.ones(20,bool),True))
    for k in range(80):
        phase=.4+(k%2)*np.pi+(.02*np.sin(k))
        if k>=45: phase+=1.4
        amplitude=4 if k in (10,11) else 0 if 20<=k<=25 else 20
        noise=12 if k==35 else .15
        y=np.floor((5+amplitude*np.sin(np.arange(20)*np.pi/2+phase)+rng.normal(0,noise,20))*4096+.5).astype(np.int64)
        good=np.ones(20,bool)
        if k==30: good[8]=False
        rows.append((y,good,k in (0,60)))
    # Full-range arithmetic, rails and signs; quality still independently gated.
    for _ in range(40):
        rows.append((rng.integers(-(1<<23),1<<23,20),np.ones(20,bool),True))
    lock=Lock(); errors=[]
    with (destination/'directed.txt').open('w') as stream:
        for k,(samples,good,gap) in enumerate(rows):
            measurement=measure(samples,good)
            delta,state,restart=lock.update(measurement['phase'],measurement['good'],gap)
            stream.write(f'{(1<<32)+k*2542:016x} {int(gap)} {measurement["phase"]} {int(measurement["good"])} '
                f'{measurement["power"]} {delta} {state} {int(restart)} '+
                ' '.join(f'{int(v)} {int(g)}' for v,g in zip(samples,good))+'\n')
            if measurement['good']:
                angle=np.arange(20)*np.pi/2
                fit=np.linalg.lstsq(np.column_stack((np.sin(angle),np.cos(angle),np.ones(20))),samples/4096,rcond=None)[0]
                error=np.angle(np.exp(1j*(measurement['phase']*2*np.pi/65536-np.arctan2(fit[1],fit[0]))))
                errors.append(float(np.degrees(error)))
    report=dict(directed_lines=len(rows),phase_units_per_turn=65536,window_pixels=[84,103],
                max_phase_error_degrees=float(np.max(abs(np.array(errors)))),
                corrections_applied=False,hardware_tested=False,cases=[])
    if report['max_phase_error_degrees']>=.04: raise AssertionError('CORDIC phase error')
    # Reuse the bit-exact horizontal-TBC output records, not fixture timing truth.
    for name in ('clean','damaged'):
        lock=Lock(); count=0; statuses=[0]*4; phase_errors=[]
        with (Path('tmp/line-tbc-vectors')/(name+'.pixels')).open() as source, \
             (destination/(name+'.txt')).open('w') as output:
            window=[]; validity=[]
            for row in source:
                value,good,clip,index,phase,pixel,line,line_phase,gap=row.split()
                pixel=int(pixel)
                if pixel==0: window=[]; validity=[]
                if 84<=pixel<=103: window.append(int(value)); validity.append(bool(int(good)))
                if pixel!=103: continue
                measurement=measure(np.array(window,dtype=np.int64),validity)
                delta,state,restart=lock.update(measurement['phase'],measurement['good'],bool(int(gap)))
                output.write(f'{line} {gap} {measurement["phase"]} {int(measurement["good"])} '
                    f'{measurement["power"]} {delta} {state} {int(restart)} '+
                    ' '.join(f'{v} {int(g)}' for v,g in zip(window,validity))+'\n')
                count+=1; statuses[state]+=1
        report['cases'].append(dict(name=name,lines=count,status_counts=statuses))
    (destination/'report.json').write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps(report,indent=2))


if __name__=='__main__': run()
