"""Live-event fixtures and independent rational/PCM expectations."""
from pathlib import Path
from fractions import Fraction
import hashlib,json,shutil
import numpy as np
from decoder.check_audio_tbc_mapper import expected
from decoder.fixed_audio_tbc import interpolate

OUT=Path('tmp/audio-timed')

def main():
    from decoder.rf_conditioning import read_lds
    from decoder.fixed_analog_audio import decode,quantize_pcm
    OUT.mkdir(exist_ok=True)
    shutil.copyfile('tmp/audio-tbc-rtl/coeff.hex',OUT/'coeff.hex')
    for p in Path('tmp/analog-audio-rtl').glob('audio_*'):
        if p.suffix in ('.hex','.svh'):shutil.copyfile(p,OUT/p.name)
    origin=2**32-100000
    n=2200;t=np.arange(n)/48000
    pcm=np.column_stack((np.rint(24000*np.sin(2*np.pi*3000*t)),np.rint(18000*np.sin(2*np.pi*1100*t)))).astype(np.int64)
    good=np.ones_like(pcm,bool);good[800:804,0]=False
    edges=[];fields=[]
    for k in range(650):
        if 100<k<113 or 250<k<253:continue
        time=k*1716/27000000
        warped=time+.005/(2*np.pi*80)*np.sin(2*np.pi*80*time)
        q=origin*256+round((10000+warped*40000000)*256)
        edges.append((q//256,q%256))
        if k==100:fields.append(q//256+1270)
    cases=[('synthetic',origin,pcm,good,edges,fields)]
    for case in json.loads(Path('docs/sync-edge-survey.json').read_text())['cases']:
        trace=Path(case['directory'])/'survey.txt'
        assert hashlib.sha256(trace.read_bytes()).hexdigest()==case['trace_sha256']
        codes=read_lds(case['source'],case['start'],case['samples'])
        assert hashlib.sha256(codes.astype('<u2').tobytes()).hexdigest()==case['codes_sha256']
        pcm,good=decode(codes,history_bits=18);pcm=quantize_pcm(pcm)
        if case['name']=='concert':
            (OUT/'concert').mkdir(exist_ok=True)
            np.savetxt(OUT/'concert/rf.hex',codes,fmt='%03x')
        edges=[];fields=[]
        for line in trace.read_text().splitlines():
            f=line.split()
            if f[0]=='FIELD' and int(f[3]):fields.append(int(f[1]))
            if f[0]=='EDGE' and int(f[6]) and int(f[7]):edges.append((int(f[4]),int(f[5])))
        cases.append((case['name'],case['start'],pcm,good,edges,fields))
    reports=[]
    for case_index,(name,origin,pcm,good,edges,fields) in enumerate(cases):
        positions=[];mapped=[];estimated=[];tick=0;frame=0
        for (ar,ap),(br,bp) in zip(edges,edges[1:]):
            aq=ar*256+ap;bq=br*256+bp
            step=round(Fraction((bq-aq)*27,1716*40*256));assert 1<=step<=13
            end=tick+step*1716
            field=next((f for f in fields if aq<=f*256<=bq),None)
            while frame*1125<end*2:
                q,g,e=expected(origin,frame,tick,end,aq,bq,True,field is not None,field or 0)
                positions.append(q/2**20);mapped.append(g);estimated.append(e);frame+=1
            tick=end
        # No EOF flush is claimed: stop at the first position awaiting future PCM.
        complete=next((i for i,(p,g) in enumerate(zip(positions,mapped)) if g and int(p)+32>=len(pcm)),frame)
        withheld=frame-complete;frame=complete
        positions=positions[:frame];mapped=mapped[:frame];estimated=estimated[:frame]
        data,valid,_=interpolate(pcm,good,np.array(positions),np.array(mapped))
        events=[]
        for i,(samples,flags) in enumerate(zip(pcm,good)):
            # Conservative deterministic availability, not measured RTL latency.
            cycle=((i+1)*5000+2)//3+1000
            events.append((cycle,0,i,int(samples[0])&65535,int(samples[1])&65535,int(flags[0])+2*int(flags[1])))
        for rf,phase in edges:events.append(((rf-origin)*2+1024,1,rf,phase,0,1))
        for rf in fields:events.append(((rf-origin)*2+round(8*1716*40/27)*2+1024,2,rf,0,0,1))
        events.sort()
        for i in range(1,len(events)):
            if events[i][0]<=events[i-1][0]:events[i]=(events[i-1][0]+1,*events[i][1:])
        directory=OUT/name;directory.mkdir(exist_ok=True)
        (directory/'events.txt').write_text('\n'.join(' '.join(map(str,x)) for x in events)+'\n')
        (directory/'expected.txt').write_text('\n'.join(f'{int(l)&65535} {int(r)&65535} {int(g[0])+2*int(g[1])} {int(e)}' for (l,r),g,e in zip(data,valid,estimated))+'\n')
        report=dict(name=name,origin=origin,events=len(events),frames=frame,withheld_tail=withheld,valid_frames=valid.sum(axis=0).tolist(),estimated_frames=sum(estimated),last_cycle=events[-1][0])
        reports.append(report)
    (OUT/'cases.txt').write_text('\n'.join(f"{r['name']} {r['origin']} {r['events']} {r['frames']} {r['last_cycle']}" for r in reports)+'\n')
    (OUT/'fixtures.json').write_text(json.dumps(reports,indent=2)+'\n');print(json.dumps(reports,indent=2))
if __name__=='__main__':main()
