"""Y/C scoring on captured FPGA pixels, using independently sampled fixture truth."""
import json,hashlib
from pathlib import Path
import numpy as np
from scipy import ndimage
from decoder.ntsc_fields import generate
from decoder.ntsc_tbc import interpolate
from decoder.ntsc_comb import separate
from decoder.fixed_line_tbc import BASE
from decoder.benchmark_ntsc_comb import metrics,phase_diagnostics,ideal_cases
from decoder.check_early_metadata import check


def case(name):
    check(name)
    root=Path('tmp/early-video'); z=np.load(root/(name+'-tagged.npz')); p=z['pixels']; d=z['descriptors']
    settings=dict(jitter_us=.65,rate_ppm=700,noise_rms=.015,missing_h=(60,61)) if name=='damaged' else {}
    fixture=generate(fields=1,full_band_burst=True,chroma_pattern='line_detail' if name=='detail' else 'bars',**settings)
    sha=hashlib.sha256(fixture['rf'].tobytes()).hexdigest()
    recorded=next(c for c in json.loads((root/'report.json').read_text())['cases'] if c['name']==name)
    assert sha==recorded['rf_sha256'],'fixture does not match simulated RF'
    positions=(p[:,:,2]-BASE)+p[:,:,3]/256
    truth={}; good=np.ones(len(fixture['truth_ire']),bool)
    for key,source in [('y','y_with_burst_ire'),('c','chroma_ire'),('i','i_ire'),('q','q_ire')]:
        truth[key]=np.array([interpolate(fixture[source],good,row)[0] for row in positions])
    active=fixture['active'][np.floor(positions).astype(np.int64)]
    active=ndimage.minimum_filter1d(active.astype(np.int8),33,axis=1,mode='constant',cval=0).astype(bool)
    interior=active.copy()
    for key in ('y','i','q'):
        flat=np.abs(np.gradient(truth[key],axis=1))<.001
        interior &= ndimage.minimum_filter1d(flat.astype(np.int8),33,axis=1,mode='constant',cval=0).astype(bool)
    f=dict(composite=p[:,:,0]/4096,valid=p[:,:,1].astype(bool),pairs=d[:,6].astype(bool),active=active,interior=interior,**truth)
    out=separate(f['composite'],f['valid'],f['pairs'])
    dest=Path('tmp/connected-comb'); dest.mkdir(parents=True,exist_ok=True)
    np.savez_compressed(dest/(name+'.npz'),**f,source_index=p[:,:,2].astype(np.uint64),source_phase=p[:,:,3].astype(np.uint8),
                        descriptors=d,rtl_y=out.y,rtl_c=out.c)
    result=dict(rf_sha256=sha,trace_sha256=hashlib.sha256((root/(name+'.trace')).read_bytes()).hexdigest(),
                complete_lines=len(p),eligible_pairs=int(f['pairs'].sum()),metrics=metrics(f))
    if name!='detail': result['phase']=phase_diagnostics(f)
    return result


def run():
    report=dict(input='captured RTL output, not substituted software pixels',hardware_tested=False,
                rf={name:case(name) for name in ('clean','damaged','detail')},ideal={name:metrics(f) for name,f in ideal_cases()})
    for name,r in report['rf'].items():
        assert r['metrics']['adaptive2d']['active']['y_rms']<(1.4 if name=='damaged' else .9)
        assert r['metrics']['adaptive2d']['reconstruction_peak']<1e-10
        if name!='detail': assert r['phase']['truth_late_picture_adjacent_phase_rms_degrees']<(2 if name=='damaged' else .15)
    assert report['rf']['detail']['metrics']['adaptive2d']['active']['y_rms']<report['rf']['detail']['metrics']['comb2d']['active']['y_rms']/5
    assert report['ideal']['luma_multiburst']['adaptive2d']['active']['y_rms']<1e-9
    report['prototype_implementation_gate_passed']=True
    report['production_picture_quality_gate_passed']=False
    report['limitations']=['colour-only vertical ambiguity','provisional filter bandwidth/adaptation','no absolute hue or real-disc validation']
    Path('tmp/connected-comb/report.json').write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps(report,indent=2))


if __name__=='__main__': run()
