"""Measured early-pilot phase quality and explicitly assumed scheduling budget."""
import json
from pathlib import Path
import numpy as np
from decoder.benchmark_ntsc_comb import rf_lines,metrics,phase_diagnostics,BASE
from decoder.ntsc_early_burst import schedule


def run():
    dest=Path('tmp/ntsc-early-burst'); dest.mkdir(parents=True,exist_ok=True)
    report=dict(implementation='software early-pilot experiment',rtl_verified=False,cases={})
    for name,pattern,settings in (
            ('clean','bars',{}),
            ('warped','bars',dict(jitter_us=.65,rate_ppm=700,noise_rms=.015)),
            ('missing-h','bars',dict(missing_h=(100,))),
            ('detail','line_detail',{})):
        f,sha=rf_lines(pattern,settings,'early')
        p=(f['source_index'].astype(np.int64)-BASE)*256+f['source_phase']
        result=dict(rf_sha256=sha,eligible_pairs=int(f['pairs'].sum()),metrics=metrics(f),
            schedule=schedule(p,f['early_pilots_q8'],f['boundaries_q8']),
            stalled_schedule=schedule(p,f['early_pilots_q8'],f['boundaries_q8'],2400))
        assert result['schedule']['expired_lines']==0
        assert result['schedule']['max_queue_wait_clocks']==0
        assert result['stalled_schedule']['expired_lines']>0
        if pattern=='bars':
            result['phase']=phase_diagnostics(f)
            assert result['phase']['truth_late_picture_adjacent_phase_rms_degrees']<(2 if name=='warped' else .15)
        assert result['metrics']['adaptive2d']['active']['y_rms']<(1.4 if name=='warped' else .9)
        report['cases'][name]=result
        np.savez_compressed(dest/(name+'.npz'),**f)
    report['rtl_quality_gate_passed']=False
    (dest/'report.json').write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps(report,indent=2))


if __name__=='__main__': run()
