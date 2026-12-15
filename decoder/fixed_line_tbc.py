"""Integer coordinate oracle and synthetic post-FM -> RTL TBC regression vectors."""
import json
import hashlib
import platform
from pathlib import Path
import numpy as np
from decoder.fixed_deemphasis import Filter
from decoder.fixed_resampler import coefficients
from decoder.ntsc_fields import generate
from decoder.ntsc_sync import recover
from decoder.video_fm import demodulate
from decoder.ntsc_tbc import refine_edge, interpolate

BASE = (1 << 32)-32


def coordinates(left, right):
    """Q8 integer positions; direct rational calculation, independent of RTL DDA."""
    if not isinstance(left,int) or not isinstance(right,int) or not 0 <= left < right < 1 << 72:
        raise ValueError('invalid Q8 interval')
    if not 2422 <= (right//256-left//256) <= 2662:
        raise ValueError('unsupported line duration')
    return [left+(j*(right-left)+455)//910 for j in range(910)]


def refined_edges(values, good, sync):
    crosses=np.flatnonzero(good[:-1] & good[1:] & (values[:-1]>=-81920) & (values[1:] < -81920))
    result={}
    for pulse in sync['pulses']:
        if pulse.kind != 1: continue
        k=np.searchsorted(crosses,pulse.end,side='left')-1
        valid=k>=0 and pulse.start-6 <= crosses[k] <= pulse.start+1
        valid=valid and (k==0 or crosses[k-1]<pulse.start-6)
        position=pulse.start*256
        if valid:
            i=int(crosses[k])
            numerator=int(values[i])+81920
            denominator=int(values[i])-int(values[i+1])
            position=i*256+(2*numerator*256+denominator)//(2*denominator)
        result[pulse.start]=(position,bool(valid))
    return result


def run(destination=Path('tmp/line-tbc-vectors')):
    destination.mkdir(parents=True,exist_ok=True)
    table=coefficients()
    report=dict(python=platform.python_version(),numpy=np.__version__,
                input_rate_hz=40000000,clock_hz=80000000,pixels_per_line=910,
                coordinate_fraction_bits=8,burst_locked=False,hardware_tested=False,cases=[])
    for name,settings in (('clean',{}),('damaged',dict(jitter_us=.65,rate_ppm=700,noise_rms=.015,
                               missing_h=(60,61),missing_vertical=((1,8),)))):
        fixture=generate(fields=2,full_band_burst=True,**settings)
        fm=demodulate(fixture['rf'],system='NTSC',cutoff_hz=5200000)
        data=np.floor(np.nan_to_num(fm.ire)*4096+.5).astype(np.int64)
        valid=fm.valid.copy()
        if name=='damaged': valid[300000:300500]=False
        filt=Filter('NTSC')
        filtered=np.empty(len(data),np.int64)
        good=np.empty(len(data),bool)
        for i,(x,g) in enumerate(zip(data,valid)):
            filtered[i],good[i],_=filt.step(int(x),bool(g))
        np.savetxt(destination/(name+'.hex'),(data&0xffffff)|(valid.astype(np.int64)<<24),fmt='%07x')
        sync=recover(filtered/4096,good)
        float_values=filtered/4096
        edges=refined_edges(filtered,good,sync)
        float_edges={pulse.start:refine_edge(float_values,good,pulse.start)
                     for pulse in sync['pulses'] if pulse.kind==1}
        lines={line['start']:line for line in sync['lines']}
        left=None; gap=True; previous_end=0; pixels=0; line_count=0; invalid=0; drops=0
        max_coordinate_error=0.
        max_float_coordinate_error=0.; sampled_errors=[]; left_float=None
        with (destination/(name+'.pixels')).open('w') as output:
            for pulse in sync['pulses']:
                if not np.all(good[previous_end:pulse.end+1]): left=None; gap=True
                previous_end=pulse.end
                if pulse.kind != 1: left=None; gap=True; continue
                line=lines[pulse.start]
                point,edge_good=edges[pulse.start]
                current=(point,edge_good,line['locked'])
                if left is not None:
                    a,ga,locked=left
                    interval_good=ga and edge_good and locked and line['locked'] and not line['missed']
                    interval_good &= 2422 <= point//256-a//256 <= 2662
                    if interval_good:
                        positions=np.array(coordinates(int(a),int(point)),np.int64)
                        ideal=a+np.arange(910)*(point-a)/910
                        max_coordinate_error=max(max_coordinate_error,float(np.max(abs(positions-ideal)))/256)
                        indices=positions[:,None]//256+np.arange(-47,49)
                        supported=np.all(good[indices],axis=1)
                        sums=np.sum(filtered[indices]*table[positions%256],axis=1)
                        rounded=(sums+65536)//131072
                        clipped=(rounded < -(1<<23)) | (rounded >= 1<<23)
                        values=np.clip(rounded,-(1<<23),(1<<23)-1)
                        supported &= ~clipped
                        right_float=float_edges[pulse.start]
                        if left_float is None or right_float is None:
                            raise AssertionError('integer refinement accepted an ambiguous float edge')
                        float_positions=left_float+np.arange(910)*(right_float-left_float)/910
                        max_float_coordinate_error=max(max_float_coordinate_error,
                            float(np.max(abs(positions/256-float_positions))))
                        if line_count%8==0:
                            reference,mask=interpolate(float_values,good,float_positions[::7])
                            sampled_errors.extend((values[::7]/4096-reference)[mask & supported[::7]])
                        for j in range(910):
                            output.write(f'{int(values[j])} {int(supported[j])} {int(clipped[j])} '
                                f'{BASE+positions[j]//256:016x} {positions[j]%256} {j} '
                                f'{BASE+a//256:016x} {a%256} {int(gap)}\n')
                        pixels+=910; line_count+=1; invalid+=int((~supported).sum()); gap=False
                    else: gap=True; drops+=1
                left=current
                left_float=float_edges[pulse.start]
        with (destination/(name+'.fields')).open('w') as output:
            for event in sync['fields']:
                output.write(f'{BASE+event["start"]:016x} {event["parity"]} {int(event["parity_known"])}\n')
        report['cases'].append(dict(name=name,samples=len(data),lines=line_count,pixels=pixels,
            invalid_pixels=invalid,dropped_intervals=drops,fields=len(sync['fields']),
            max_coordinate_rounding_samples=max_coordinate_error,
            max_coordinate_error_vs_float_ns=max_float_coordinate_error*25,
            sampled_pixel_count=len(sampled_errors),
            sampled_pixel_max_error_ire=float(np.max(abs(np.array(sampled_errors)))),
            sampled_pixel_rms_error_ire=float(np.sqrt(np.mean(np.square(sampled_errors)))),
            input_sha256=hashlib.sha256((destination/(name+'.hex')).read_bytes()).hexdigest(),
            expected_pixels_sha256=hashlib.sha256((destination/(name+'.pixels')).read_bytes()).hexdigest()))
        if max_float_coordinate_error >= .004 or np.max(abs(np.array(sampled_errors))) >= .08:
            raise AssertionError('fixed line mapping error budget')
    (destination/'report.json').write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps(report,indent=2))


if __name__=='__main__': run()
