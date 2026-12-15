import json,hashlib
from pathlib import Path
import numpy as np
from decoder.fixed_video_fm import demodulate,write_coefficients
from decoder.video_fm import synthesize,demodulate as floating
from decoder.ntsc_fields import generate


def run():
    dest=Path('tmp/video-fm');dest.mkdir(parents=True,exist_ok=True);write_coefficients(dest)
    n=np.arange(32768)
    amplitude=np.full(len(n),.8);amplitude[12000:13000]=0
    rf=synthesize(30+30*np.sin(2*np.pi*3e6*n/40e6),system='NTSC',amplitude=amplitude)
    good=np.ones(len(n),bool);good[17000]=False
    effective_good=good.copy();effective_good[20000]=False # RTL must detect the unflagged index jump.
    result=demodulate(rf,effective_good)
    base=(1<<63)-16384
    indices=np.array([base+int(k)+(128 if k>=20000 else 0) for k in n],np.uint64)
    with (dest/'unit.txt').open('w') as out:
        for x,g,i in zip(rf,good,indices): out.write(f'{x} {int(g)} {int(i):016x}\n')
    with (dest/'unit.expected').open('w') as out:
        for x,g,i in zip(result['sample'],result['good'],indices[96:]-np.uint64(96)): out.write(f'{x} {int(g)} {int(i):016x}\n')
    reports=[]
    for name,settings in [('clean',{}),('damaged',dict(jitter_us=.65,rate_ppm=700,noise_rms=.015,missing_h=(60,61))),('detail',dict(chroma_pattern='line_detail'))]:
        settings.setdefault('chroma_pattern','bars')
        f=generate(fields=1,full_band_burst=True,**settings)
        rf=f['rf'][:220000];a=demodulate(rf);b=floating(rf,system='NTSC',cutoff_hz=5200000)
        j=a['index'];ok=a['good']&b.valid[j];error=a['sample'][ok]/4096-b.ire[j[ok]]
        np.savetxt(dest/(name+'.rf'),rf,fmt='%03x')
        np.savetxt(dest/(name+'.fm'),(a['sample']&0xffffff)|(a['good'].astype(np.int64)<<24),fmt='%07x')
        reports.append(dict(name=name,samples=len(rf),fm_samples=len(j),rf_sha256=hashlib.sha256(rf.tobytes()).hexdigest(),
                            float_difference_rms_ire=float(np.sqrt(np.mean(error**2))),float_difference_peak_ire=float(np.max(abs(error)))))
    report=dict(hardware_tested=False,unit_samples=len(n),cases=reports)
    (dest/'report.json').write_text(json.dumps(report,indent=2)+'\n');print(json.dumps(report,indent=2))


if __name__=='__main__':run()
