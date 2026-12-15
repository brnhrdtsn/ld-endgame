"""Ideal 4*fsc quadrature fixtures plus full RF colour regression artifacts."""
import hashlib
import json
from pathlib import Path
import numpy as np
from decoder.ntsc_fields import generate
from decoder.video_fm import demodulate
from decoder.video_deemphasis import apply

BARS=np.array([[65,0,0],[50,20,0],[50,0,20],[50,-20,0],[50,0,-20],[30,14,14]],float)


def ideal_lines(count=8,pattern='bars'):
    if count<2 or pattern not in ('bars','line_detail'): raise ValueError('invalid fixture')
    pixel=np.arange(910); active=(pixel>=136)&(pixel<888)
    choice=np.clip(((pixel-136)*6//752),0,5)
    y=np.zeros((count,910)); i=y.copy(); q=y.copy()
    y[:,active]=BARS[choice[active],0]; i[:,active]=BARS[choice[active],1]; q[:,active]=BARS[choice[active],2]
    if pattern=='line_detail':
        y[1::2,active]+=10; i[1::2,active]*=-1
    angle=pixel[None,:]*np.pi/2+np.arange(count)[:,None]*np.pi+np.pi
    c=i*np.sin(angle)+q*np.cos(angle)
    return dict(composite=y+c,y=y,c=c,i=i,q=q,active=np.broadcast_to(active,y.shape).copy())


def run():
    dest=Path('tmp/ntsc-colour-fixtures'); dest.mkdir(parents=True,exist_ok=True)
    report=dict(calibrated_broadcast_bars=False,hardware_tested=False,cases=[])
    for name,pattern,settings in (('bars','bars',{}),('line_detail','line_detail',{}),
            ('bars-warped','bars',dict(jitter_us=.65,rate_ppm=700,noise_rms=.015))):
        ideal=ideal_lines(pattern=pattern)
        np.savez_compressed(dest/(name+'-4fsc.npz'),**ideal)
        fixture=generate(fields=1,full_band_burst=True,chroma_pattern=pattern,**settings)
        fm=demodulate(fixture['rf'],system='NTSC',cutoff_hz=5200000)
        values,valid=apply(fm.ire,system='NTSC',valid=fm.valid)
        # Smooth envelope interiors only: transition response is reported separately later.
        interior=fixture['active'].copy()
        for key in ('y_with_burst_ire','i_ire','q_ire'):
            interior &= np.abs(np.gradient(fixture[key]))<1e-6
        interior &= valid
        error=values[interior]-fixture['truth_ire'][interior]
        result=dict(name=name,pattern=pattern,settings=settings,samples=len(values),interior_samples=int(interior.sum()),
            recovered_composite_rms_error_ire=float(np.sqrt(np.mean(error**2))),
            recovered_composite_peak_error_ire=float(np.max(np.abs(error))),
            rf_sha256=hashlib.sha256(fixture['rf'].tobytes()).hexdigest())
        np.savez_compressed(dest/(name+'-rf.npz'),rf=fixture['rf'],truth=fixture['truth_ire'],
            y=fixture['y_with_burst_ire'],c=fixture['chroma_ire'],i=fixture['i_ire'],q=fixture['q_ire'],
            active=fixture['active'],recovered=values,valid=valid,
            warp_nominal=fixture['warp_nominal'],warp_actual=fixture['warp_actual'])
        # Separate measured regression bounds for noiseless and deliberately noisy inputs.
        result['rms_regression_bound_ire']=1.5 if settings else .2
        if result['interior_samples']<100000 or result['recovered_composite_rms_error_ire']>result['rms_regression_bound_ire']:
            raise AssertionError(result)
        report['cases'].append(result)
    (dest/'report.json').write_text(json.dumps(report,indent=2)+'\n'); print(json.dumps(report,indent=2))


if __name__=='__main__': run()
