"""Offline bounded FM repair comparison; production oracle/RTL are unchanged."""
import json
from pathlib import Path
import shutil
import numpy as np
from decoder.fixed_video_fm import coefficients, angle, ZERO, SCALE, demodulate_centered_q4
from decoder.rf_conditioning import condition, read_lds
from decoder.video_fm import synthesize


def repair_intervals(value, good, support, wrapped, mode, limit=16):
    """Repair only short, fully supported runs bracketed by original good data.

    A streaming implementation would need up to limit+1 intervals of lookahead.
    Never bridge acquisition, invalid RF support, capture end or a long gap.
    """
    if mode not in ('reject','wrap_clip','interpolate') or limit < 1:
        raise ValueError('repair configuration')
    result=np.where(good,value,0).copy(); usable=good.copy()
    changed=np.zeros(len(good),bool)
    edges=np.diff(np.r_[False,~good,False].astype(np.int8))
    for a,b in zip(np.flatnonzero(edges==1),np.flatnonzero(edges==-1)):
        if (mode=='reject' or a==0 or b==len(good) or b-a>limit or
                not support[a:b].all()): continue
        if mode=='wrap_clip': result[a:b]=wrapped[a:b]
        else:
            den=b-a+1;k=np.arange(1,den,dtype=np.int64)
            result[a:b]=(value[a-1]*(den-k)+value[b]*k+den//2)//den
        usable[a:b]=True;changed[a:b]=True
    return result,usable,changed


def demodulate(samples, good, mode='reject',limit=16, *, guard_limit=80):
    if type(guard_limit) is not int or not 65 <= guard_limit <= 96:
        raise ValueError('guard limit must fit verified 65..96-sample budget')
    h,l=coefficients();x=np.where(good,samples,0).astype(np.int64)
    q=(np.convolve(x,h,'full')[:len(x)]+65536)>>17
    clip=(q<-(1<<17))|(q>=(1<<17));q=np.clip(q,-(1<<17),(1<<17)-1)
    i=np.r_[np.zeros(31,np.int64),x[:-31]]
    support=(np.convolve(good.astype(np.int64),np.ones(63,np.int64),'full')[:len(x)]==63)&~clip
    phase=angle(i,q);delta=(np.diff(phase)+(1<<23))%(1<<24)-(1<<23)
    p=i*i+q*q;supported=support[1:]&support[:-1]
    raw_good=supported&(p[1:]>=1507052)&(p[:-1]>=1507052)&(delta>0)
    value=((delta-ZERO)*SCALE+(1<<19))>>20
    # Positive-turn interpretation, clipped to upstream's 1.5..30 MHz bounds.
    turn=np.clip(delta%(1<<24),629146,12582912)
    wrapped=((turn-ZERO)*SCALE+(1<<19))>>20
    repair_good=raw_good
    if mode=='guarded_interpolate':
        # Nearby positive phase steps can also be corrupted. Exclude 32
        # intervals either side; retain raw_good separately for diagnostics.
        suspect=np.convolve((~raw_good).astype(np.int64),np.ones(65,np.int64),'same')>0
        repair_good=~suspect
        repaired,usable,changed=repair_intervals(value,repair_good,supported,wrapped,'interpolate',guard_limit)
    else:
        repaired,usable,changed=repair_intervals(value,raw_good,supported,wrapped,mode,limit)
    filtered=(np.convolve(repaired,l,'full')[:len(value)]+65536)>>17
    valid=np.convolve(usable.astype(np.int64),np.ones(129,np.int64),'full')[:len(value)]==129
    original=np.convolve(raw_good.astype(np.int64),np.ones(129,np.int64),'full')[:len(value)]==129
    affected=np.convolve(changed.astype(np.int64),np.ones(129,np.int64),'full')[:len(value)]>0
    valid &= (filtered>=-(1<<23))&(filtered<(1<<23))
    return dict(index=np.arange(len(samples)-96),sample=np.clip(filtered[95:],-(1<<23),(1<<23)-1),
                good=valid[95:],original_good=original[95:],repaired=affected[95:],
                repaired_intervals=int(changed.sum()))


def run():
    dest=Path('tmp/fm-repair');dest.mkdir(exist_ok=True)
    measurements=[];n=32768;t=np.arange(n)
    for tone in (0,100000,1000000,3579545):
        truth=40+20*np.sin(2*np.pi*tone*t/40e6)
        clean=synthesize(truth,system='NTSC');rf=condition(clean)
        baseline=demodulate(rf['sample'],rf['good'])
        oracle=demodulate_centered_q4(rf['sample'],rf['good'],power_min=1507052)
        assert np.array_equal(baseline['sample'],oracle['sample']) and np.array_equal(baseline['good'],oracle['good'])
        for width in (1,6,16,128):
            damaged=clean.copy();damaged[16000:16000+width]=0
            r=condition(damaged)
            for mode in ('reject','wrap_clip','interpolate','guarded_interpolate'):
                out=demodulate(r['sample'],r['good'],mode)
                region=np.arange(15700,16428);ok=out['good'][region]
                # Compare with clean fixed front end to isolate damage/repair;
                # also retain absolute error to the independently known stimulus.
                error=(out['sample'][region]-baseline['sample'][region])/4096
                absolute=out['sample'][region]/4096-truth[region]
                measurements.append(dict(tone_hz=tone,zero_samples=width,mode=mode,
                    repaired_intervals=out['repaired_intervals'],invalid_outputs=int((~ok).sum()),
                    valid_rms_vs_clean=float(np.sqrt(np.mean(error[ok]**2))),
                    valid_peak_vs_clean=float(abs(error[ok]).max()),
                    valid_rms_vs_truth=float(np.sqrt(np.mean(absolute[ok]**2)))))
    report=dict(scope='Offline experiment, no repair RTL. Synthetic known input plus clean-front-end comparator; error metrics count usable outputs and must be read with missing counts.',limit=16,guarded_mode=dict(guard_each_side=32,maximum_expanded_gap=80,maximum_lookahead_intervals=113),synthetic=measurements,real=[])
    (dest/'comparison.json').write_text(json.dumps(report,indent=2)+'\n');print(json.dumps(real,indent=2))

if __name__=='__main__':run()
