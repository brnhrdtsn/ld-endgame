"""Burst-only FIR evaluation on exact RTL measurement windows; no FPGA changes."""
from pathlib import Path
import json,hashlib
import numpy as np
from decoder.fixed_burst import measure,wrap
from decoder.burst_bracket_study import Burst,baseline
R=Path(__file__).resolve().parents[1]
Q=np.array(json.loads((R/'tmp/title-wave/offline-burst-filter.json').read_text())['q17_coefficients'],dtype=np.int64)
MIN=107374182400
TARGETS={'low':[173063510],'353':[173665321],'899':[173089797],'926':[172951257,173889604],'971':[172928214]}

def inspect(x,g=None):
    x=np.asarray(x,dtype=np.int64)
    assert x.shape==(50,)
    if g is None:g=np.ones(50,bool)
    y=(np.convolve(x,Q,'valid')+65536)>>17
    support=np.convolve((~g).astype(int),(Q!=0).astype(int),'valid')==0
    a=measure(x[15:35],g[15:35]);b=measure(y,support)
    peak=float(np.max(abs(x[15:35]-np.mean(x[15:35])))/4096)
    return dict(raw=a,filtered=b,supported=bool(support.all()),peak_ire=peak,peak_ok=peak<=30)

def causal(rows,bound):
    """Preserve raw-good. Qualify filtered recovery against last raw-good, max2bad.
    No filtered recovery may acquire/extend the raw-good anchor itself.
    """
    anchor=None;previous=None;bad=0;output=[]
    for row in rows:
        a=row['raw'];b=row['filtered'];line=row['line'];gap=row['gap']
        connected=previous is not None and 2422<=line-previous<=2662 and not gap
        if not connected:anchor=None;bad=0
        if a['good']:
            anchor=a['phase'];bad=0;output.append(dict(good=True,phase=a['phase'],recovered=False))
        else:
            bad+=1;pred=wrap(anchor+bad*32768) if anchor is not None else 0
            good=bool(anchor is not None and bad<=2 and row['supported'] and row['peak_ok'] and b['good'] and abs(wrap(b['phase']-pred))<=bound)
            output.append(dict(good=good,phase=b['phase'] if good else a['phase'],recovered=good))
            if not row['supported']:anchor=None
        previous=line
    return output

def run():
    result={'coefficients_q17':Q.tolist(),'real':[],'synthetic':[]}
    for name,targets in TARGETS.items():
        p=R/'tmp/burst-six-study'/name/'yc1.txt';a=np.loadtxt(p,dtype=np.int64)
        events={int(t.split()[1]):list(map(int,t.split()[1:])) for t in (p.parent/'events1.txt').read_text().splitlines() if t.startswith('PHASE ')}
        rows=[]
        for line in np.unique(a[:,0]):
            v=a[a[:,0]==line];v=v[np.argsort(v[:,1])]
            if len(v)!=50 or not np.array_equal(v[:,1],np.arange(69,119)):continue
            row=inspect(v[:,2]+v[:,3],v[:,4].astype(bool));event=events[int(line)]
            assert (row['raw']['phase'],row['raw']['power'],row['raw']['good'])==(event[4],event[5],bool(event[1]))
            row.update(line=int(line),gap=bool(event[3]));rows.append(row)
        policies={bound:causal(rows,bound) for bound in [512,2048,4096]}
        changes=[dict(line=r['line'],raw_good=r['raw']['good'],filtered_good=r['filtered']['good'],filtered_phase_change=wrap(r['filtered']['phase']-r['raw']['phase']),peak_ok=r['peak_ok']) for r in rows if r['raw']['good']!=r['filtered']['good']]
        cases=[]
        for target in targets:
            i=next(i for i,r in enumerate(rows) if r['line']==target);case=dict(rows[i]);case['guarded_recovery']={str(bound):policies[bound][i] for bound in policies}
            case['neighbours']=rows[max(0,i-2):i]+rows[i+1:i+3];cases.append(case)
        result['real'].append(dict(name=name,sha256=hashlib.sha256(p.read_bytes()).hexdigest(),records=len(rows),raw_good=sum(r['raw']['good'] for r in rows),filtered_good=sum(r['filtered']['good'] for r in rows),raw_good_lost=sum(r['raw']['good'] and not r['filtered']['good'] for r in rows),changes=changes,targets=cases,guarded_recovered={str(k):sum(v['recovered'] for v in out) for k,out in policies.items()}))
    rng=np.random.default_rng(1102026);n=np.arange(69,119)
    for kind in ['clean','noisy_colour','weak','absent','white_noise','phase_jump','coherent_interference']:
        raw=filtered=peak=legacy=0;errors=[];guard={512:0,2048:0,4096:0}
        for trial in range(4000):
            phase=rng.uniform(-np.pi,np.pi);amp=4 if kind=='weak' else 0 if kind in ['absent','white_noise'] else 20
            noise=12 if kind=='white_noise' else 3 if kind=='noisy_colour' else 0
            angle=n*np.pi/2+phase+(np.where(n>=94,np.pi/2,0) if kind=='phase_jump' else 0)
            envelope=np.ones(50) if kind=='coherent_interference' else ((n>=76)&(n<112))
            x=np.rint((7+amp*envelope*np.sin(angle)+rng.normal(0,noise,50))*4096).astype(np.int64)
            row=inspect(x);raw+=row['raw']['good'];filtered+=row['filtered']['good'];peak+=row['filtered']['good'] and row['peak_ok']
            expected=wrap(round(phase*65536/(2*np.pi)))
            if kind in ['clean','noisy_colour']:errors.append(abs(wrap(row['filtered']['phase']-expected))*360/65536)
            # Established colour anchor, followed by one candidate; true phase is known in signal fixtures.
            anchorphase=expected if kind not in ['white_noise','coherent_interference'] else 4172
            legacy_rows=[Burst(10000,True,True,False,anchorphase,500000000000),Burst(12542,True,True,False,wrap(anchorphase+32768),500000000000),Burst(15084,row['raw']['good'],True,False,row['raw']['phase'],row['raw']['power'])];legacy+=baseline(legacy_rows)[-1]['good']
            previous=dict(raw=dict(good=True,phase=wrap(anchorphase+32768),power=500000000000),filtered={},supported=True,peak_ok=True,line=10000,gap=False)
            row.update(line=12542,gap=False)
            for bound in guard:guard[bound]+=causal([previous,row],bound)[1]['recovered']
        result['synthetic'].append(dict(kind=kind,cases=4000,raw_accept=int(raw),existing_holdover_accept=int(legacy),filtered_accept=int(filtered),peak_accept=int(peak),guarded_additions=guard,phase_error_median_deg=float(np.median(errors)) if errors else None,phase_error_max_deg=max(errors) if errors else None))
    # A bad support bit contributing to any filtered output must invalidate the full burst.
    x=np.rint(20*np.sin(n*np.pi/2+.4)*4096).astype(np.int64);invalid=0
    for k in range(1,49):
        g=np.ones(50,bool);g[k]=False;assert not inspect(x,g)['filtered']['good'];invalid+=1
    result['invalid_support_checks']=invalid
    checks=0
    for bound in [512,2048,4096]:
        start=dict(raw=dict(good=True,phase=1000,power=500000000000),filtered={},supported=True,peak_ok=True,line=10000,gap=False)
        bad=dict(raw=dict(good=False,phase=0,power=0),filtered=dict(good=True,phase=wrap(1000+32768),power=500000000000),supported=True,peak_ok=True,line=12542,gap=False)
        for mutation in [{},{'gap':True},{'supported':False},{'peak_ok':False},{'line':10000},{'line':9999},{'line':12663}]:
            trial=dict(bad,**mutation);assert causal([start,trial],bound)[-1]['recovered']==(not mutation);checks+=1
        rows=[start]+[dict(bad,line=10000+i*2542,filtered=dict(good=True,phase=wrap(1000+i*32768),power=500000000000)) for i in range(1,5)]
        assert [x['recovered'] for x in causal(rows,bound)]==[False,True,True,False,False];checks+=1
        assert not causal(rows[1:],bound)[0]['recovered'];checks+=1
    result['directed_guard_checks']=checks
    for source in result['real']:
        for target in source['targets']:
            neighbours=target['neighbours'];prior=next((x for x in reversed(neighbours) if x['line']<target['line'] and x['raw']['good']),None);after=next((x for x in neighbours if x['line']>target['line'] and x['raw']['good']),None)
            if prior and after:
                left_steps=round((target['line']-prior['line'])/2542);right_steps=round((after['line']-target['line'])/2542)
                predicted=wrap(prior['raw']['phase']+left_steps*32768);next_implied=wrap(after['raw']['phase']-right_steps*32768)
                target['neighbour_phase_proxy']=dict(predicted=predicted,next_implied=next_implied,endpoint_difference=wrap(next_implied-predicted),raw_difference=wrap(target['raw']['phase']-predicted),filtered_difference=wrap(target['filtered']['phase']-predicted),caveat='Neighbour consistency proxy, not clean-ground-truth phase.')

    result['limitations']='Fixed31tap filter; current burst detector, not exact ld-decode. Guard is experimental offline only; raw-good measurements preserved and raw-good false positives remain possible. No new fit/RTL/board change.'
    (R/'docs/burst-six-filter-study.json').write_text(json.dumps(result,indent=2)+'\n')
    print(json.dumps(dict(real=[{k:x[k] for k in ['name','records','raw_good','filtered_good','raw_good_lost','guarded_recovered']} for x in result['real']],targets=[dict(name=x['name'],line=t['line'],filtered=t['filtered'],peak=t['peak_ire'],guards=t['guarded_recovery']) for x in result['real'] for t in x['targets']],synthetic=result['synthetic']),indent=2))
if __name__=='__main__':run()
