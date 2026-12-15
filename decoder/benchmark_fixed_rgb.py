import json
from pathlib import Path
import numpy as np
from decoder.fixed_ntsc_rgb import decode,oscillator,coefficients,matrix
from decoder.ntsc_rgb import decode as floating
from decoder.fixed_ntsc_comb import separate
from decoder.ntsc_rgb_fixture import bars


def run():
    dest=Path('tmp/fixed-rgb'); dest.mkdir(parents=True,exist_ok=True)
    report=dict(hardware_tested=False,rgb_rtl_implemented=False,cases=[])
    def check(name,y,c,x,good,black):
        fixed=decode(y,c,x,good,black_ire=black)
        ref=floating(y/4096,c/4096,x/4096,good,black_ire=black)
        assert np.array_equal(fixed['valid'],ref.valid),name
        error=fixed['rgb'][ref.valid]/65536-ref.rgb[ref.valid]
        result=dict(name=name,black_ire=black,pixels=int(ref.valid.sum()),rgb_rms=float(np.sqrt(np.mean(error**2))),rgb_peak=float(abs(error).max()))
        assert result['rgb_peak']<.001,result
        report['cases'].append(result)
        np.savez_compressed(dest/(name+'-setup-'+str(black)+'.npz'),y=y,c=c,composite=x,
                            in_valid=good,rgb=fixed['rgb'],out_valid=fixed['valid'],
                            phase=fixed['phase'],burst_good=fixed['burst_good'])
    for black in (0,7.5):
        for phase in (0,.37,2.1,-2.4):
            f=bars(phase=phase,black=black); x=np.floor(f['composite']*4096+.5).astype(np.int64)
            good=np.ones(x.shape,bool); comb=separate(x,good,np.ones(len(x),bool))
            check('ideal-'+str(phase),comb['y'],comb['c'],x,comb['valid'],black)
        for name in ('clean','damaged','detail'):
            f=np.load('tmp/connected-comb/'+name+'.npz'); x=np.floor(f['composite']*4096+.5).astype(np.int64)
            comb=separate(x,f['valid'],f['pairs'])
            check(name,comb['y'],comb['c'],x,comb['valid'],black)
    phases=np.arange(-32768,32768); sc=np.array([oscillator(int(p)) for p in phases])/65536
    error=sc-np.stack((np.sin(phases*2*np.pi/65536),np.cos(phases*2*np.pi/65536)),axis=-1)
    report['oscillator_peak_error']=float(abs(error).max())
    assert report['oscillator_peak_error']<.00032
    report['compared_pixels']=sum(c['pixels'] for c in report['cases'])
    # Analytic bounds use arbitrary-precision integers, not sampled video levels.
    mixed_bound=1<<32
    accumulator_bound=mixed_bound*sum(abs(int(k)) for k in coefficients())+(1<<16)
    uv_bound=(accumulator_bound>>17)+1
    matrix_bound=max((1<<31)+30720,1<<31)*max(int(matrix(b)[0]) for b in (0,7.5))
    matrix_bound+=uv_bound*max(max(abs(int(m[1])),abs(int(m[2])),abs(int(m[3]))+abs(int(m[4]))) for m in (matrix(0),matrix(7.5)))
    report['bounds']=dict(mixed_abs=mixed_bound,fir_accumulator_abs=accumulator_bound,
                         uv_abs=uv_bound,matrix_accumulator_abs=matrix_bound,rgb_abs=(matrix_bound+(1<<19))>>20)
    assert accumulator_bound < 1<<55 and matrix_bound < 1<<55 and report['bounds']['rgb_abs']<1<<39
    report['fir_q17']=coefficients().tolist()
    report['matrix_q24']={str(b):matrix(b).tolist() for b in (0,7.5)}
    (dest/'report.json').write_text(json.dumps(report,indent=2)+'\n'); print(json.dumps(report,indent=2))


if __name__=='__main__': run()
