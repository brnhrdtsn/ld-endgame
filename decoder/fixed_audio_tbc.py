"""Compressed-coefficient 64-tap audio TBC engine oracle, Q20 source positions."""
import json
from pathlib import Path
import numpy as np
from decoder.audio_tbc import resample,Anchor,FieldStart,LINE_TICKS

OUT=Path('tmp/audio-tbc-rtl')
OFFSETS=np.arange(-31,33)
WIDTHS=(22,18,14,10)

def kernel(mu):
    c=(5/6)*np.sinc((5/6)*(OFFSETS-mu))*np.kaiser(64,8)
    return c/c.sum()

def coefficients():
    result=[]
    for phase in range(16):
        a,b,c,d=[kernel((phase+i)/16) for i in (-1,0,1,2)]
        q=np.rint(np.array([b,(-2*a-3*b+6*c-d)/6,(a-2*b+c)/2,
                            (-a+3*b-3*c+d)/6])*2**21).astype(np.int64)
        for j,bits in enumerate(WIDTHS):
            q[j,31]+=(2**21 if j==0 else 0)-q[j].sum()
            assert np.all((q[j]>=-(1<<(bits-1)))&(q[j]<(1<<(bits-1))))
        result.append(q)
    return np.array(result)

def interpolate(pcm,good,positions,mapped):
    table=coefficients();output=np.zeros((len(positions),2),np.int64)
    valid=np.zeros_like(output,bool)
    fixed=np.rint(np.where(np.isfinite(positions),positions,0)*2**20).astype(np.int64)
    for n,position in enumerate(fixed):
        center,frac=divmod(int(position),2**20);phase,sub=divmod(frac,65536)
        indices=center+OFFSETS
        if not mapped[n] or indices[0]<0 or indices[-1]>=len(pcm):continue
        c=table[phase,3].copy()
        for j in (2,1,0):c=((c*sub+32768)>>16)+table[phase,j]
        v=(np.sum(pcm[indices]*c[:,None],axis=0)+(1<<20))>>21
        valid[n]=good[indices].all(axis=0)
        output[n]=np.where(valid[n],np.clip(v,-32768,32767),0)
    return output,valid,fixed

def generate():
    from decoder.test_audio_tbc import AudioTBCTests
    from decoder.rf_conditioning import read_lds
    from decoder.fixed_analog_audio import decode,quantize_pcm
    import hashlib
    OUT.mkdir(exist_ok=True)
    table=coefficients();words=[]
    for phase in range(16):
        for tap in range(64):
            word=0;shift=0
            for j,bits in enumerate(WIDTHS):
                word|=(int(table[phase,j,tap])&((1<<bits)-1))<<shift;shift+=bits
            words.append(word)
    (OUT/'coeff.hex').write_text(''.join(f'{x:016x}\n' for x in words))
    cases=[]
    for speed in (.985,1.,1.015):
        pcm,good,anchors=AudioTBCTests().fixture(speed)
        cases.append((f'speed-{speed}',np.rint(pcm*28000).astype(np.int64),good,anchors,0,[],4800))
    t=np.arange(6000)/48000
    def warp(t):return t+.005/(2*np.pi*80)*np.sin(2*np.pi*80*t)
    fine=np.arange(130001)/1e6;original=np.interp(t,warp(fine),fine)
    pcm=np.repeat(np.rint(28000*np.sin(2*np.pi*3000*original))[:,None],2,axis=1).astype(np.int64)
    anchors=[]
    for tick in range(0,2700000,LINE_TICKS):
        q=round(warp(tick/27000000)*40000000*256)
        anchors.append(Anchor(tick,q//256,q%256))
    cases.append(('varying-speed',pcm,np.ones_like(pcm,bool),anchors,0,[],4800))
    survey=json.loads(Path('docs/sync-edge-survey.json').read_text())
    for case in survey['cases']:
        trace=Path(case['directory'])/'survey.txt'
        assert hashlib.sha256(trace.read_bytes()).hexdigest()==case['trace_sha256']
        codes=read_lds(case['source'],case['start'],case['samples'])
        assert hashlib.sha256(codes.astype('<u2').tobytes()).hexdigest()==case['codes_sha256']
        pcm,good=decode(codes,history_bits=18);pcm=quantize_pcm(pcm)
        anchors=[];fields=[];tick=0;previous=None
        for line in trace.read_text().splitlines():
            f=line.split()
            if f[0]=='FIELD':fields.append(FieldStart(int(f[1]),int(f[2]),good=bool(int(f[3]))))
            if f[0]!='EDGE':continue
            _,_,_,index,phase,g,locked=map(int,f[1:])
            if not(g and locked):continue
            current=index+phase/256
            if previous is not None:tick+=round((current-previous)/(40000000*1001/15750000))*LINE_TICKS
            anchors.append(Anchor(tick,index,phase));previous=current
        frames=int(anchors[-1].tick*48000//27000000)
        cases.append((case['name'],pcm,good,anchors,case['start']-29301,fields,frames))
    all_pcm=[];all_good=[];requests=[];expected=[];reports=[];base=0
    for name,pcm,good,anchors,origin,fields,frames in cases:
        ref=resample(pcm,good,source_first_rf=origin,anchors=anchors,first_frame=0,frames=frames,fields=fields)
        mapped=np.isfinite(ref.source_pcm_position)
        out,valid,pos=interpolate(pcm,good,ref.source_pcm_position,mapped)
        np.testing.assert_array_equal(valid,ref.valid)
        error=(out-ref.pcm)[valid]
        rms=float(np.sqrt(np.mean(error**2)));peak=float(np.max(np.abs(error)))
        assert rms<.6 and peak<2,(name,rms,peak)
        report=dict(name=name,frames=frames,valid_frames=valid.sum(axis=0).tolist(),rms_error_pcm16_lsb=rms,peak_error_pcm16_lsb=peak)
        if name.startswith('speed-') or name=='varying-speed':
            truth=28000*np.sin(2*np.pi*3000*np.arange(frames)/48000)
            ok=valid[:,0];rms_truth=float(np.sqrt(np.mean((out[ok,0]-truth[ok])**2)))
            assert rms_truth<28
            report['corrected_tone_rms_pcm16_lsb']=rms_truth
        reports.append(report)
        for n in range(frames):
            center=int(pos[n]>>20);fraction=int(pos[n]&((1<<20)-1))
            # Missing edge mappings still request a silent media frame at a bounded position.
            if not mapped[n]:center=max(31,min(len(pcm)-33,round(n)))
            supported=bool(mapped[n] and center>=31 and center+32<len(pcm))
            center+=base
            requests.append((center,fraction,int(supported),int(ref.estimated_timing[n])))
            expected.append((int(out[n,0]),int(out[n,1]),int(valid[n,0])+2*int(valid[n,1])))
        all_pcm.extend(pcm);all_good.extend(good);base+=len(pcm)
    data=np.asarray(all_pcm);good=np.asarray(all_good)
    words=(data[:,0]&65535)|((data[:,1]&65535)<<16)|(good[:,0].astype(np.int64)<<32)|(good[:,1].astype(np.int64)<<33)
    np.savetxt(OUT/'input.hex',words,fmt='%09x')
    (OUT/'requests.hex').write_text(''.join(f'{(c<<22)|(f<<2)|(g<<1)|e:022x}\n' for c,f,g,e in requests))
    (OUT/'expected.hex').write_text(''.join(f'{(l&65535)|((r&65535)<<16)|(g<<32):09x}\n' for l,r,g in expected))
    (OUT/'counts.svh').write_text(f'localparam integer INPUTS={len(data)},OUTPUTS={len(requests)};\n')
    Path('docs/fixed-audio-tbc.json').write_text(json.dumps(dict(cases=reports,input_frames=len(data),output_frames=len(requests),scope='Fixed resampling engine; anchor mapping remains software, no clock-domain or HDMI integration'),indent=2)+'\n')
    print(json.dumps(reports,indent=2))

if __name__=='__main__':generate()
