"""Software early-pilot experiment; no future horizontal edge in prediction."""
import numpy as np
from decoder.fixed_line_tbc import coordinates
from decoder.fixed_corrected_tbc import source_shift
from decoder.fixed_burst import Lock, measure
from decoder.ntsc_burst_slope import correct


def predict(boundaries):
    """Predict each line from the preceding complete interval, or nominal seed."""
    b=np.asarray(boundaries,dtype=np.int64)
    d=np.full(len(b),round(2542.222222222*256),np.int64)
    for k in range(1,len(b)):
        if b[k-1,1]==b[k,0]: d[k]=b[k-1,1]-b[k-1,0]
    return d


def early_correct(boundaries,tags,pairs,sample):
    b=np.asarray(boundaries,dtype=np.int64); tags=np.array(tags,copy=True)
    predicted=predict(b); tracker=Lock(); positions=[]; pilots=[]
    for k,((a,_),d) in enumerate(zip(b,predicted)):
        p=np.array(coordinates(int(a),int(a+d)),np.int64)
        pilots.append(p[84:104].copy())
        values,valid=sample(p[84:104]); m=measure(values,valid)
        delta,state,restart=tracker.update(m['phase'],m['good'],bool(tags[k,6]))
        p+=source_shift(int(d),delta if state in (2,3) else 0)
        tags[k,4:6]=(state,int(restart)); positions.append(p)
    # Baseline descriptors are an additional conservative offline eligibility
    # gate. Future hardware must regenerate them for this controller.
    p,applied,qualified=correct(positions,b,tags,pairs)
    return p,applied,qualified,tags,np.array(pilots)


def schedule(positions,pilots,boundaries,extra_stall_clocks=0):
    """Proposed serial schedule, not a cycle-exact RTL simulation.

    40 MSPS capture / 80 MHz compute. Wait for all pilot support; reserve
    104 requests even though only 20 burst samples are needed, plus 128
    clocks for drain/measurement/division/control. Main requests every 4 clocks.
    """
    p=np.asarray(positions); pilot=np.asarray(pilots); rows=[]
    finish=0
    b=np.asarray(boundaries)
    for k in range(len(p)):
        # Also charge work for fallback rows. A missing next pilot gets a
        # conservative 400-source-sample timeout after the current right edge.
        if k+1<len(p) and b[k,1]==b[k+1,0]:
            ready=2*max(int(pilot[k+1,-1]//256)+49,int(b[k,1]//256)+220)
        else:
            ready=2*(int(b[k,1]//256)+400)
        start=max(ready,finish)+104*4+128+extra_stall_clocks
        clocks=start+4*np.arange(910)
        ages=clocks//2-(p[k]//256-47)
        finish=int(clocks[-1])+16
        rows.append((int(ages.max()),int(finish),int(ready),int(start)))
    return dict(lines=len(rows),max_support_age_samples=max((r[0] for r in rows),default=0),
                expired_lines=sum(r[0]>=4096 for r in rows),
                max_queue_wait_clocks=max((r[3]-r[2]-104*4-128-extra_stall_clocks for r in rows),default=0),
                extra_stall_clocks=extra_stall_clocks,
                modeled_only=True)
