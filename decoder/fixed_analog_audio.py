"""Causal integer analog-audio oracle and isolated RTL coefficient/vector generator."""
import json,hashlib
from pathlib import Path
import numpy as np
from scipy import signal
from decoder.analog_audio import CARRIERS,decode_block

OUT=Path('tmp/analog-audio-rtl')
ANGLES=np.array([2097152,1238021,654136,332050,166669,83416,41718,20860,10430,5215,2608,1304,652,326,163,81],dtype=np.int64)


def coefficients():
    def quant(k):
        q=np.floor(k*131072+.5).astype(np.int64);q[len(q)//2]+=131072-q.sum();return q
    common=quant(signal.firwin(101,1/5,window=('kaiser',9)))
    channel=quant(signal.firwin(801,150000,fs=8000000,window=('kaiser',9)))
    low=quant(signal.firwin(401,20000,fs=400000,window=('kaiser',9)))
    res=np.rint(signal.firwin(481,1/25,window=('kaiser',9))*24*131072).astype(np.int64)
    res=np.pad(res,(0,23))
    b,a=signal.bilinear([5.3e-6,1],[75e-6,1],fs=400000)
    b0,a1=int(round(b[0]*131072)),int(round(-a[1]*131072));b1=131072-b0-a1
    osc=np.clip(np.rint(np.cos(np.arange(4096)*2*np.pi/4096)*32768),-32767,32767).astype(np.int64)
    steps=np.rint(CARRIERS/8000000*2**32).astype(np.int64)
    return common,channel,low,res,(b0,b1,a1),osc,steps


def fir(x,good,k,decim,shift,width):
    v=(np.convolve(np.where(good,x,0),k,'full')[:len(x)]+(1<<(shift-1)))>>shift
    g=np.convolve(good.astype(np.int64),np.ones(len(k),np.int64),'full')[:len(x)]==len(k)
    g&=(v>=-(1<<(width-1)))&(v<(1<<(width-1)))
    v=(v+(1<<(width-1)))%(1<<width)-(1<<(width-1))
    return v[decim-1::decim],g[decim-1::decim]


def demod(i,q,good):
    x=np.where(i<0,-i,i).copy();y=np.where(i<0,-q,q).copy()
    z=np.where(i<0,np.where(q<0,-8388608,8388608),0).astype(np.int64)
    for n,a in enumerate(ANGLES):
        positive=y>=0;xx=x.copy()
        x=np.where(positive,x+(y>>n),x-(y>>n));y=np.where(positive,y-(xx>>n),y+(xx>>n));z+=np.where(positive,a,-a)
    phase=(z+8388608)%16777216-8388608;valid=good&(x>=53)
    delta=np.r_[0,(np.diff(phase)+8388608)%16777216-8388608]
    valid&=np.r_[False,valid[:-1]]
    return np.where(valid,delta,0),valid


def quantize_pcm(values,bits=16):
    """Round signed Q23 PCM to a narrower width, saturating rather than wrapping."""
    if not 2 <= bits <= 24:
        raise ValueError('PCM width must be 2..24')
    shift=24-bits
    rounded=np.asarray(values,dtype=np.int64)
    if shift:rounded=(rounded+(1<<(shift-1)))>>shift
    return np.clip(rounded,-(1<<(bits-1)),(1<<(bits-1))-1)


def decode(codes,good=None,history_bits=24):
    if not 8 <= history_bits <= 24:raise ValueError('history width must be 8..24')
    common,channel,low,res,(b0,b1,a1),osc,steps=coefficients()
    good=np.ones(len(codes),bool) if good is None else good
    x,g=fir(2*np.asarray(codes,dtype=np.int64)-1023,good,common,5,13,18)
    outputs=[];masks=[]
    for step in steps:
        phase=(np.arange(len(x),dtype=np.int64)*step)%2**32;idx=phase>>20
        i,ig=fir((x*osc[idx]+16384)>>15,g,channel,20,17,18)
        q,qg=fir((x*(-osc[(idx-1024)%4096])+16384)>>15,g,channel,20,17,18)
        d,dg=demod(i,q,ig&qg);previous_x=previous_y=0;de=np.zeros_like(d)
        for n in range(len(d)):
            if not dg[n]:previous_x=previous_y=0;continue
            value=(b0*int(d[n])+b1*previous_x+a1*previous_y+65536)>>17
            de[n]=value;previous_x=int(d[n]);previous_y=value
        shift=24-history_bits
        a,ag=fir(quantize_pcm(de,history_bits),dg,low,8,17-shift,24)
        a=quantize_pcm(a,history_bits)
        output=[];valid=[]
        for m in range((len(a)*24+24)//25):
            pos,phase=divmod(m*25,24)
            if pos>=len(a):break
            indices=pos-np.arange(21);inside=indices>=0;safe=np.maximum(indices,0)
            value=(np.sum(np.where(inside&ag[safe],a[safe],0)*res[phase+24*np.arange(21)])+(1<<(16-shift)))>>(17-shift)
            ok=bool((inside&ag[safe]).all() and -(1<<23)<=value<(1<<23))
            output.append(value if ok else 0);valid.append(ok)
        outputs.append(output);masks.append(valid)
    return np.array(outputs,dtype=np.int64).T,np.array(masks,bool).T


def precision_report(pcm,valid,baseline,baseline_valid):
    """Bound added storage error independently of final 16-bit quantization."""
    assert np.array_equal(valid,baseline_valid),'Narrowing changed valid support'
    error=(pcm-baseline)[valid]/256
    rms=float(np.sqrt(np.mean(error**2)))
    peak=float(np.max(np.abs(error)))
    assert rms<.1 and peak<.5,(rms,peak)
    return dict(history_bits=18,output_bits=16,storage_error_rms_pcm16_lsb=rms,
                storage_error_peak_pcm16_lsb=peak,
                final_quantization_rms_pcm16_lsb=float(np.sqrt(np.mean((quantize_pcm(pcm)[valid]-pcm[valid]/256)**2))),
                validity_unchanged=True)


def align_reference(reference, masks, time):
    """Windowed-sinc fractional alignment; linear interpolation attenuates tones."""
    position=(time-50/40000000)*48000
    indices=np.floor(position).astype(np.int64)[:,None]+np.arange(-47,49)
    inside=(indices>=0)&(indices<len(reference))
    safe=np.clip(indices,0,len(reference)-1)
    weights=np.sinc(position[:,None]-indices)*np.kaiser(96,9)
    weights/=weights.sum(axis=1)[:,None]
    aligned=np.sum(reference[safe]*weights[:,:,None],axis=1)
    valid=(inside[:,:,None]&masks[safe]).all(axis=1)
    return aligned,valid


def generate():
    OUT.mkdir(exist_ok=True)
    common,channel,low,res,de,osc,steps=coefficients()
    for name,values,bits in [('common',common,18),('channel',channel,18),('lowpass',low,18),('resample',res,18),('oscillator',osc,16)]:
        (OUT/f'audio_{name}.hex').write_text(''.join(f'{int(v)&((1<<bits)-1):0{(bits+3)//4}x}\n' for v in values))
    (OUT/'audio_coeffs.svh').write_text(f'localparam logic [31:0] AUDIO_PHASE_L=32\'d{steps[0]}, AUDIO_PHASE_R=32\'d{steps[1]};\nlocalparam integer AUDIO_B0={de[0]},AUDIO_B1={de[1]},AUDIO_A1={de[2]};\n')
    count=1200000;t=np.arange(count)/40000000
    rf=511.5+180*np.cos(2*np.pi*8.1e6*t)
    for carrier,tone,amp in zip(CARRIERS,[1000,3000],[50,35]):rf+=amp*np.cos(2*np.pi*carrier*t-25000/tone*np.cos(2*np.pi*tone*t))
    codes=np.rint(rf).astype(np.int64);pcm,valid=decode(codes,history_bits=18)
    baseline,bg=decode(codes)
    reference,rg,_=decode_block(codes)
    time=(np.arange(len(pcm))*2500/3-29301)/40000000
    aligned,aligned_good=align_reference(reference,rg,time)
    selected=valid.all(axis=1)&aligned_good.all(axis=1)&(time>.006)&(time<.024)
    assert selected.sum()>700
    report={'precision':precision_report(pcm,valid,baseline,bg)}
    for ch,tone in enumerate([1000,3000]):
        values=pcm[:,ch]*200000/8388608;truth=aligned[:,ch]
        rms=float(np.sqrt(np.mean((values[selected]-truth[selected])**2)))
        basis=np.exp(-2j*np.pi*tone*time[selected]);gain=abs(np.mean(values[selected]*basis))/abs(np.mean(truth[selected]*basis))
        assert .999<gain<1.001,(ch,gain)
        assert rms<10,(ch,rms)
        final_values=quantize_pcm(pcm[:,ch])*200000/32768
        final_rms=float(np.sqrt(np.mean((final_values[selected]-truth[selected])**2)))
        assert final_rms<10
        report[str(ch)]=dict(rms_error_hz=rms,gain_ratio=float(gain),pcm16_rms_error_hz=final_rms)
    # Actual vectors include a validity gap, followed by a fresh reset in the testbench.
    good=np.ones(count,bool);good[600000:604000]=False
    pcm,valid=decode(codes,good,history_bits=18)
    np.savetxt(OUT/'input.hex',codes|(good.astype(np.int64)<<10),fmt='%03x')
    words=(pcm[:,0]&0xffffff)|((pcm[:,1]&0xffffff)<<24)|(valid[:,0].astype(np.int64)<<48)|(valid[:,1].astype(np.int64)<<49)
    np.savetxt(OUT/'expected.hex',words,fmt='%013x')
    (OUT/'counts.svh').write_text(f'localparam integer INPUTS={count},OUTPUTS={len(pcm)};\n')
    report.update(input_samples=count,pcm_frames=len(pcm),valid_frames=valid.sum(axis=0).tolist(),scope='Causal fixed-point candidate versus floating reference; synthetic only; no TBC/CX/AC3/audio clock servo.',coefficients=de)
    Path('docs/fixed-analog-audio.json').write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps(report,indent=2))


if __name__=='__main__':generate()
