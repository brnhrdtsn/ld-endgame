"""Compare unchanged constant correction with offline two-burst affine mapping."""
import json
from pathlib import Path
import numpy as np
from decoder.benchmark_ntsc_comb import rf_lines, metrics, phase_diagnostics


def run():
    dest=Path('tmp/ntsc-burst-slope'); dest.mkdir(parents=True,exist_ok=True)
    report=dict(implementation='offline software experiment',hardware_tested=False,cases={})
    for name,pattern,settings in (
            ('clean','bars',{}),
            ('warped','bars',dict(jitter_us=.65,rate_ppm=700,noise_rms=.015)),
            ('missing-h','bars',dict(missing_h=(100,))),
            ('detail','line_detail',{})):
        cases={}
        for enabled in (False,True):
            f,sha=rf_lines(pattern,settings,burst_slope=enabled)
            result=dict(rf_sha256=sha,eligible_pairs=int(f['pairs'].sum()),
                        corrected_lines=int(f['slope_applied'].sum()),metrics=metrics(f))
            if pattern=='bars': result['phase']=phase_diagnostics(f)
            cases['slope' if enabled else 'constant']=result
            if enabled: np.savez_compressed(dest/(name+'.npz'),**f)
        assert cases['constant']['rf_sha256']==cases['slope']['rf_sha256']
        report['cases'][name]=cases
        if pattern=='bars':
            bound=2.0 if name=='warped' else .15
            assert cases['slope']['phase']['truth_late_picture_adjacent_phase_rms_degrees']<bound
            assert cases['slope']['metrics']['adaptive2d']['active']['y_rms']<(1.4 if name=='warped' else .8)
        else:
            assert cases['slope']['metrics']['adaptive2d']['active']['y_rms']<.9
    report['rtl_quality_gate_passed']=False
    report['storage']=dict(current_samples=4096,
        conservative_two_intervals_plus_left_support_samples=2*2662+47,
        nominal_two_intervals_plus_left_support_samples=2*2542.222222222+47,
        note='Lower bound before pilot/divider/request delays: offline future pilot uses the next right H edge. Does not fit existing store.')
    (dest/'report.json').write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps(report,indent=2))


if __name__=='__main__': run()
