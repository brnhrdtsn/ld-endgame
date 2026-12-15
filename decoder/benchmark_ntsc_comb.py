"""RF-connected colour -> fixed TBC oracle -> floating Y/C comb benchmarks."""
import json
import hashlib
from pathlib import Path
import numpy as np
from scipy import ndimage,signal
from decoder.ntsc_comb import separate,filters,RADIUS
from decoder.ntsc_colour import ideal_lines
from decoder.ntsc_fields import generate
from decoder.video_fm import demodulate
from decoder.fixed_deemphasis import Filter
from decoder.fixed_resampler import coefficients
from decoder.fixed_line_tbc import BASE,coordinates,refined_edges
from decoder.fixed_corrected_tbc import source_shift
from decoder.fixed_burst import Lock,measure
from decoder.ntsc_metadata import Metadata
from decoder.ntsc_sync import recover
from decoder.ntsc_tbc import interpolate


def rf_lines(pattern,settings,burst_slope=False):
    fixture=generate(fields=1,full_band_burst=True,chroma_pattern=pattern,**settings)
    fm=demodulate(fixture['rf'],system='NTSC',cutoff_hz=5200000)
    filt=Filter('NTSC'); data=np.floor(np.nan_to_num(fm.ire)*4096+.5).astype(np.int64)
    filtered=np.empty(len(data),np.int64); good=np.empty(len(data),bool)
    for k,(v,g) in enumerate(zip(data,fm.valid)): filtered[k],good[k],_=filt.step(int(v),bool(g))
    sync=recover(filtered/4096,good); edges=refined_edges(filtered,good,sync)
    lines={line['start']:line for line in sync['lines']}; table=coefficients()
    tracker=Lock(); metadata=Metadata(); next_field=0
    def sample(positions):
        support=positions[:,None]//256+np.arange(-47,49)
        value=(np.sum(filtered[support]*table[positions%256],axis=1)+65536)//131072
        valid=np.all(good[support],axis=1)&(value>=-(1<<23))&(value<(1<<23))
        return np.clip(value,-(1<<23),(1<<23)-1),valid
    rows=[]; masks=[]; positions=[]; pairs=[]; tags=[]; boundaries=[]
    left=None; gap=True; end=0
    for pulse in sync['pulses']:
        if not np.all(good[end:pulse.end+1]): left=None; gap=True
        end=pulse.end
        if pulse.kind!=1: left=None; gap=True; continue
        event=lines[pulse.start]; point,edge_good=edges[pulse.start]
        if left is not None:
            a,ga,locked=left
            accepted=ga and edge_good and locked and event['locked'] and not event['missed']
            accepted &= 2422<=point//256-a//256<=2662
            if accepted:
                coords=np.array(coordinates(int(a),int(point)),np.int64)
                pilot,pilot_good=sample(coords[84:104]); measured=measure(pilot,pilot_good)
                delta,state,restart=tracker.update(measured['phase'],measured['good'],gap)
                coords+=source_shift(point-a,delta if state in (2,3) else 0)
                row,mask=sample(coords); index=BASE+a//256
                while next_field<len(sync['fields']) and sync['fields'][next_field]['start']<=a//256:
                    f=sync['fields'][next_field]; metadata.field(BASE+f['start'],f['parity'],f['parity_known']); next_field+=1
                desc=metadata.line(index,bool(mask.all()),state,gap,restart)
                rows.append(row/4096); masks.append(mask); positions.append(coords); pairs.append(desc.pair)
                tags.append((index,desc.field,desc.slot,int(desc.known),state,int(restart),int(gap)))
                boundaries.append((a,point))
                gap=False
            else: gap=True
        left=(point,edge_good,event['locked'])
    positions=np.array(positions); valid_truth=np.ones(len(data),bool)
    slope_applied=np.zeros(len(positions),bool)
    early_pilots=np.empty((0,20),np.int64)
    if burst_slope=='early':
        from decoder.ntsc_early_burst import early_correct
        positions,slope_applied,pairs,tags,early_pilots=early_correct(boundaries,tags,pairs,sample)
    elif burst_slope:
        from decoder.ntsc_burst_slope import correct
        positions,slope_applied,pairs=correct(positions,boundaries,tags,pairs)
    if burst_slope:
        sampled=[sample(p) for p in positions]
        rows=[r/4096 for r,m in sampled]; masks=[m for r,m in sampled]
        whole=np.all(masks,axis=1)
        pairs &= whole & np.r_[False,whole[:-1]]
    truth={}
    for key,source in (('y','y_with_burst_ire'),('c','chroma_ire'),('i','i_ire'),('q','q_ire')):
        truth[key]=np.array([interpolate(fixture[source],valid_truth,p/256)[0] for p in positions])
    active=np.array([fixture['active'][p//256] for p in positions])
    active=ndimage.minimum_filter1d(active.astype(np.int8),33,axis=1,mode='constant',cval=0).astype(bool)
    interior=active.copy()
    for key in ('y','i','q'):
        flat=np.abs(np.gradient(truth[key],axis=1))<.001
        interior &= ndimage.minimum_filter1d(flat.astype(np.int8),33,axis=1,mode='constant',cval=0).astype(bool)
    return dict(composite=np.array(rows),valid=np.array(masks),pairs=np.array(pairs),active=active,interior=interior,
                source_index=(BASE+positions//256).astype(np.uint64),source_phase=(positions%256).astype(np.uint8),
                tags=np.array(tags,dtype=np.uint64),slope_applied=slope_applied,
                boundaries_q8=np.array(boundaries,dtype=np.int64),early_pilots_q8=early_pilots,**truth),hashlib.sha256(fixture['rf'].tobytes()).hexdigest()


def metrics(f):
    results={}
    for mode in ('notch','comb2d','adaptive2d'):
        r=separate(f['composite'],f['valid'],f['pairs'],mode=mode)
        result={}
        for region in ('active','interior'):
            mask=f[region]&r.valid
            result[region]=dict(pixels=int(mask.sum()),y_rms=float(np.sqrt(np.mean((r.y[mask]-f['y'][mask])**2))),
                c_rms=float(np.sqrt(np.mean((r.c[mask]-f['c'][mask])**2))),
                y_peak=float(np.max(abs(r.y[mask]-f['y'][mask]))),c_peak=float(np.max(abs(r.c[mask]-f['c'][mask]))))
        result['mean_comb_weight']=float(np.mean(r.comb_weight[f['active']&r.valid]))
        result['reconstruction_peak']=float(np.max(abs((r.y+r.c-f['composite'])[r.valid])))
        results[mode]=result
    return results


def phase_diagnostics(f):
    def adjacent_phase(rows,first,last):
        angle=np.arange(first,last)*np.pi/2
        basis=np.column_stack((np.sin(angle),np.cos(angle),np.ones(last-first)))
        fit=np.linalg.lstsq(basis,rows[:,first:last].T,rcond=None)[0]
        phase=np.arctan2(fit[1],fit[0])
        error=np.angle(np.exp(1j*(phase[1:]-phase[:-1]-np.pi)))
        return float(np.sqrt(np.mean(np.degrees(error[f['pairs'][1:]])**2)))
    return dict(burst_adjacent_phase_rms_degrees=adjacent_phase(f['composite'],84,104),
        truth_early_picture_adjacent_phase_rms_degrees=adjacent_phase(f['c'],285,330),
        truth_late_picture_adjacent_phase_rms_degrees=adjacent_phase(f['c'],790,840))


def ideal_cases():
    for name in ('bars','line_detail','luma_multiburst','chroma_only_vertical'):
        f=ideal_lines(count=8,pattern='line_detail' if name=='line_detail' else 'bars')
        if name=='luma_multiburst':
            x=np.arange(910); y=np.full(910,50.)
            for a,b,freq in ((136,320,2.5e6),(320,510,3.5795454545e6),(510,700,4.2e6),(700,888,1e6)):
                y[a:b]+=20*np.sin(2*np.pi*freq*x[a:b]/(4*315e6/88))
            f['y']=np.tile(y,(8,1)); f['c'][:]=0; f['composite']=f['y'].copy()
        elif name=='chroma_only_vertical':
            # Intentionally indistinguishable from line-constant fsc luma in 2D.
            x=np.arange(910); f['y'][:]=50
            f['c']=np.tile(20*np.sin(x*np.pi/2),(8,1)); f['composite']=f['y']+f['c']
        f['valid']=np.ones_like(f['composite'],bool); f['pairs']=np.ones(8,bool); f['pairs'][0]=False
        f['active'][0]=False
        f['interior']=f['active'].copy()
        for edge in (136,261,386,512,637,762,888,320,510,700): f['interior'][:,max(0,edge-24):edge+25]=False
        yield name,f


def run():
    dest=Path('tmp/ntsc-comb-reference'); dest.mkdir(parents=True,exist_ok=True)
    band,low=filters()
    report=dict(implementation='floating software reference only',hardware_tested=False,
        fir_taps=len(band),lookahead_pixels=RADIUS,coefficients_sha256=hashlib.sha256(band.tobytes()+low.tobytes()).hexdigest(),ideal={},rf={})
    frequencies=np.array([0,1e6,2e6,2.5795454545e6,3.0795454545e6,3.5795454545e6,4.0795454545e6,4.5795454545e6,5.2e6])
    _,response=signal.freqz(band,worN=frequencies,fs=4*315e6/88)
    report['chroma_filter_gain']=[dict(hz=float(hz),gain=float(abs(gain))) for hz,gain in zip(frequencies,response)]
    for name,f in ideal_cases(): report['ideal'][name]=metrics(f)
    for name,pattern,settings in (('bars','bars',{}),('line_detail','line_detail',{}),
            ('bars-warped','bars',dict(jitter_us=.65,rate_ppm=700,noise_rms=.015))):
        f,sha=rf_lines(pattern,settings)
        result=metrics(f); result.update(lines=len(f['pairs']),eligible_pairs=int(f['pairs'].sum()),rf_sha256=sha)
        if pattern=='bars': result['phase_diagnostics']=phase_diagnostics(f)
        report['rf'][name]=result
        output=separate(f['composite'],f['valid'],f['pairs'])
        np.savez_compressed(dest/(name+'.npz'),**f,separated_y=output.y,separated_c=output.c,
            separated_valid=output.valid,comb_weight=output.comb_weight)
    # Regression limits record this prototype, including its known RF phase limitation.
    ideal=report['ideal']
    if ideal['luma_multiburst']['adaptive2d']['active']['y_rms']>1e-9: raise AssertionError('lost correlated luma detail')
    if ideal['line_detail']['adaptive2d']['active']['y_rms']>2: raise AssertionError('vertical fallback regressed')
    bounds={'bars':(1.6,1.6),'line_detail':(.9,.9),'bars-warped':(2.5,2.5)}
    for name,(yb,cb) in bounds.items():
        actual=report['rf'][name]['adaptive2d']['active']
        if actual['y_rms']>yb or actual['c_rms']>cb: raise AssertionError((name,actual))
    report['rtl_quality_gate_passed']=False
    report['remaining_limitations']=['RF line phase drift away from burst', 'colour-only vertical ambiguity',
        'provisional symmetric chroma bandwidth and threshold tuning', 'no RGB/absolute hue or real-disc validation']
    (dest/'report.json').write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps(report,indent=2))


if __name__=='__main__': run()
