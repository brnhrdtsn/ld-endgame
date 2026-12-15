"""Same-line correction oracle: pilot phase followed by original-source resampling."""
import hashlib
import json
from pathlib import Path
import numpy as np
from decoder.fixed_burst import measure, wrap, MEASURED
from decoder.fixed_deemphasis import Filter
from decoder.fixed_line_tbc import BASE, refined_edges
from decoder.fixed_resampler import coefficients
from decoder.ntsc_sync import recover

DENOMINATOR=910*16384


def source_shift(duration, correction):
    """Signed Q8 source shift, nearest rounding with ties away from zero."""
    product=int(duration)*int(correction)
    return ((abs(product)+DENOMINATOR//2)//DENOMINATOR)*(-1 if product<0 else 1)


def run():
    dest=Path('tmp/corrected-tbc-vectors'); dest.mkdir(parents=True,exist_ok=True)
    source=Path('tmp/line-tbc-vectors'); bursts=Path('tmp/burst-tracker-vectors')
    table=coefficients(); report=dict(corrections_applied=True,hardware_tested=False,
        phase_metric='Residual against pilot acquired relative target, not true timing/hue error',cases=[])
    old_report=json.loads((source/'report.json').read_text())
    for old in old_report['cases']:
        name=old['name']; encoded=np.loadtxt(source/(name+'.hex'),dtype=np.int64,converters=lambda s:int(s,16))
        data=(encoded&0xffffff); data=np.where(data&0x800000,data-0x1000000,data)
        valid=(encoded&0x1000000)!=0
        filt=Filter('NTSC'); filtered=np.empty(len(data),np.int64); good=np.empty(len(data),bool)
        for k,(value,g) in enumerate(zip(data,valid)):
            filtered[k],good[k],_=filt.step(int(value),bool(g))
        sync=recover(filtered/4096,good); edges=refined_edges(filtered,good,sync)
        points=sorted(p for p,g in edges.values()); right=dict(zip(points[:-1],points[1:]))
        before=[]; after=[]; shift_max=0; states=[0]*4; line_count=0; invalid=0
        with (source/(name+'.pixels')).open() as raw, (bursts/(name+'.txt')).open() as bfile, (dest/(name+'.pixels')).open('w') as output:
            for bline in bfile:
                fields=bline.split(); tag=int(fields[0],16); gap,phase,quality,power,delta,state,restart=map(int,fields[1:8])
                rows=[next(raw).split() for _ in range(910)]
                a=(int(rows[0][6],16)-BASE)*256+int(rows[0][7]); duration=right[a]-a
                shift=source_shift(duration,delta if state in (2,3) else 0)
                shift_max=max(shift_max,abs(shift)); states[state]+=1
                positions=np.array([(int(r[3],16)-BASE)*256+int(r[4])+shift for r in rows],np.int64)
                indices=positions[:,None]//256+np.arange(-47,49)
                sums=np.sum(filtered[indices]*table[positions%256],axis=1)
                rounded=(sums+65536)//131072; clipped=(rounded<-(1<<23))|(rounded>=(1<<23))
                values=np.clip(rounded,-(1<<23),(1<<23)-1); supported=np.all(good[indices],axis=1)&~clipped
                if state==MEASURED:
                    measured=measure(values[84:104],supported[84:104])
                    if measured['good']:
                        before.append(delta*360/65536)
                        after.append(wrap(measured['phase']-phase-delta)*360/65536)
                for j,r in enumerate(rows):
                    output.write(f'{values[j]} {int(supported[j])} {int(clipped[j])} {BASE+positions[j]//256:016x} {positions[j]%256} {j} {tag:016x} {r[7]} {gap} {state} {restart} {delta}\n')
                line_count+=1; invalid+=int((~supported).sum())
        result=dict(name=name,samples=len(data),pixels=line_count*910,lines=line_count,fields=old['fields'],
                    dropped_intervals=old['dropped_intervals'],invalid_pixels=invalid,status_counts=states,
                    max_shift_samples=shift_max/256,measured_bursts=len(after),
                    uncorrected_error_rms_degrees=float(np.sqrt(np.mean(np.square(before)))),
                    corrected_error_rms_degrees=float(np.sqrt(np.mean(np.square(after)))),
                    corrected_error_max_degrees=float(np.max(np.abs(after))),
                    input_sha256=hashlib.sha256((source/(name+'.hex')).read_bytes()).hexdigest(),
                    expected_sha256=hashlib.sha256((dest/(name+'.pixels')).read_bytes()).hexdigest())
        if result['corrected_error_rms_degrees']>=result['uncorrected_error_rms_degrees']:
            raise AssertionError('same-line correction did not reduce relative phase error')
        report['cases'].append(result)
    (dest/'report.json').write_text(json.dumps(report,indent=2)+'\n'); print(json.dumps(report,indent=2))


if __name__=='__main__': run()
