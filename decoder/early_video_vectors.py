"""RF -> post-FM stimulus and causal early-anchor integer pixel oracle."""
import hashlib,json
from pathlib import Path
import numpy as np
from decoder.ntsc_fields import generate
from decoder.video_fm import demodulate
from decoder.fixed_deemphasis import Filter
from decoder.fixed_line_tbc import BASE,coordinates,refined_edges
from decoder.fixed_resampler import coefficients
from decoder.fixed_corrected_tbc import source_shift
from decoder.fixed_burst import Lock,measure
from decoder.ntsc_sync import recover


def run():
    dest=Path('tmp/early-video'); dest.mkdir(parents=True,exist_ok=True)
    table=coefficients(); report=dict(hardware_tested=False,cases=[])
    for name,settings in [('clean',{}),('damaged',dict(jitter_us=.65,rate_ppm=700,noise_rms=.015,missing_h=(60,61))),('detail',{})]:
        f=generate(fields=1,full_band_burst=True,chroma_pattern='line_detail' if name=='detail' else 'bars',**settings)
        fm=demodulate(f['rf'],system='NTSC',cutoff_hz=5200000)
        data=np.floor(np.nan_to_num(fm.ire)*4096+.5).astype(np.int64); valid=fm.valid
        filt=Filter('NTSC'); filtered=np.empty(len(data),np.int64); good=np.empty(len(data),bool)
        for k,(v,g) in enumerate(zip(data,valid)): filtered[k],good[k],_=filt.step(int(v),bool(g))
        np.savetxt(dest/(name+'.hex'),(data&0xffffff)|(valid.astype(np.int64)<<24),fmt='%07x')
        sync=recover(filtered/4096,good); edges=refined_edges(filtered,good,sync)
        lines={l['start']:l for l in sync['lines']}; tracker=Lock(); previous=None; end=0; pixels=0; bursts=0
        def sample(p):
            support=p[:,None]//256+np.arange(-47,49)
            v=(np.sum(filtered[support]*table[p%256],axis=1)+65536)//131072
            clip=(v<-(1<<23))|(v>=(1<<23))
            return np.clip(v,-(1<<23),(1<<23)-1),np.all(good[support],axis=1)&~clip,clip
        with (dest/(name+'.pixels')).open('w') as out,(dest/(name+'.bursts')).open('w') as bout:
            for pulse in sync['pulses']:
                if not np.all(good[end:pulse.end+1]): previous=None; tracker=Lock()
                end=pulse.end
                if pulse.kind!=1: previous=None; tracker=Lock(); continue
                a,eg=edges[pulse.start]; event=lines[pulse.start]
                if not(eg and event['locked'] and not event['missed']): previous=None; continue
                adjacent=previous is not None and 2422<=a//256-previous['a']//256<=2662
                duration=int(a-previous['a']) if adjacent else 650809
                raw=np.array(coordinates(int(a),int(a+duration)),np.int64)
                if raw[103]//256+48>=len(data): continue
                vals,ok,_=sample(raw[84:104]); m=measure(vals,ok)
                delta,state,restart=tracker.update(m['phase'],m['good'],not adjacent)
                pos=raw+source_shift(duration,delta if state in (2,3) else 0)
                anchor=int(pos[93]+pos[94]); tag=BASE+a//256
                bout.write(f'{tag:016x} {int(not adjacent)} {m["phase"]} {int(m["good"])} {m["power"]} {delta} {state} {int(restart)}\n'); bursts+=1
                if adjacent:
                    span=anchor-previous['anchor']
                    slope=state==previous['state']==2 and not restart and 2*2422*256<=span<=2*2662*256
                    coords=(1820*previous['anchor']+(2*np.arange(910)-187)*span+1820)//3640 if slope else previous['pos']
                    vals,ok,clip=sample(coords)
                    for j,p in enumerate(coords):
                        out.write(f'{vals[j]} {int(ok[j])} {int(clip[j])} {BASE+p//256:016x} {p%256} {j} '
                                  f'{BASE+previous["a"]//256:016x} {previous["a"]%256} {int(previous["gap"])} '
                                  f'{previous["state"]} {int(previous["restart"])} {int(slope)}\n')
                    pixels+=910
                previous=dict(a=a,pos=pos,anchor=anchor,state=state,restart=restart,gap=not adjacent)
        with (dest/(name+'.fields')).open('w') as out:
            for event in sync['fields']: out.write(f'{BASE+event["start"]:016x} {event["parity"]} {int(event["parity_known"])}\n')
        report['cases'].append(dict(name=name,samples=len(data),expected_pixels=pixels,bursts=bursts,fields=len(sync['fields']),
            rf_sha256=hashlib.sha256(f['rf'].tobytes()).hexdigest(),expected_sha256=hashlib.sha256((dest/(name+'.pixels')).read_bytes()).hexdigest()))
    (dest/'report.json').write_text(json.dumps(report,indent=2)+'\n'); print(json.dumps(report,indent=2))


if __name__=='__main__': run()
