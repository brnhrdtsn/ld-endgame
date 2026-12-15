"""Finite-support NTSC RF discriminator: integer oracle for streaming RTL.

Output sample j describes interval j+0.5 of the RF source, as in video_fm.
The last 96 intervals need future RF and are not emitted by a finite capture.
"""
import numpy as np
from scipy import signal

ANGLES = np.floor(np.arctan(2.0**-np.arange(16))*2**24/(2*np.pi)+.5).astype(np.int64)
ZERO = 3397386
SCALE = 843294


def coefficients():
    h = np.floor(-signal.remez(63, [1e6, 19e6], [1], type='hilbert', fs=40e6)*131072+.5).astype(np.int64)
    # Enforce the exact odd symmetry and zero even-offset taps of the design.
    h[1::2] = 0
    h[32:] = -h[:31][::-1]
    l = np.floor(signal.firwin(129, 5200000, fs=40e6, window=('kaiser',8))*131072+.5).astype(np.int64)
    l[64] += 131072-l.sum()
    return h,l


def angle(x,y):
    x,y=np.asarray(x,np.int64).copy(),np.asarray(y,np.int64).copy()
    neg=x<0
    z=np.where(neg,np.where(y>=0,1<<23,-(1<<23)),0).astype(np.int64)
    x,y=np.where(neg,-x,x),np.where(neg,-y,y)
    for k,a in enumerate(ANGLES):
        positive=y>=0
        x,y=x+np.where(positive,y>>k,-(y>>k)),y+np.where(positive,-(x>>k),x>>k)
        z+=np.where(positive,a,-a)
    return (z+(1<<23))%(1<<24)-(1<<23)


def demodulate(codes, good=None, *, power_min=6028210):
    codes=np.asarray(codes)
    if codes.ndim!=1 or len(codes)<193 or np.any(codes<0) or np.any(codes>1023) or np.any(codes!=np.floor(codes)):
        raise ValueError('need at least 193 unsigned 10-bit ADC samples')
    good=np.ones(len(codes),bool) if good is None else np.asarray(good,bool)
    if good.shape!=codes.shape: raise ValueError('good shape')
    return demodulate_centered_q4((2*codes.astype(np.int64)-1023)*16, good, power_min=power_min)


def demodulate_centered_q4(samples, good=None, *, power_qualifier=None, power_min=6028210):
    """Signed 17-bit RF, in units of 1/16 of the original centered ADC code.

    Centered ADC convention is 2*unsigned_code-1023. No rounding back to 10 bits.
    """
    if type(power_min) is not int or not 0 < power_min < (1 << 37):
        raise ValueError("positive 37-bit power threshold required")
    samples=np.asarray(samples)
    if samples.ndim!=1 or len(samples)<193 or np.any(samples < -65536) or np.any(samples > 65535) or np.any(samples!=np.floor(samples)):
        raise ValueError('need at least 193 signed 17-bit Q4 RF samples')
    good=np.ones(len(samples),bool) if good is None else np.asarray(good,bool)
    if good.shape!=samples.shape: raise ValueError('good shape')
    h,l=coefficients()
    x=np.where(good,samples.astype(np.int64),0)
    # Integer direct convolution is independent of the folded RTL schedule.
    q=(np.convolve(x,h,'full')[:len(x)]+65536)>>17
    q_clipped=(q < -(1<<17)) | (q >= (1<<17))
    q=np.clip(q,-(1<<17),(1<<17)-1)
    i=np.r_[np.zeros(31,np.int64),x[:-31]]
    support=(np.convolve(good.astype(np.int64),np.ones(63,np.int64),'full')[:len(x)]==63) & ~q_clipped
    phase=angle(i,q)
    delta=(phase[1:]-phase[:-1]+(1<<23))%(1<<24)-(1<<23)
    power=i*i+q*q
    # Experimental software hook; default remains the exact existing RTL oracle.
    power_good = power >= power_min if power_qualifier is None else power_qualifier(power, support)
    ok=support[1:] & support[:-1] & power_good[1:] & power_good[:-1] & (delta>0)
    value=((delta-ZERO)*SCALE+(1<<19))>>20
    value=np.where(ok,value,0)
    filtered=(np.convolve(value,l,'full')[:len(value)]+65536)>>17
    valid=np.convolve(ok.astype(np.int64),np.ones(129,np.int64),'full')[:len(value)]==129
    clipped=(filtered<-(1<<23))|(filtered>=(1<<23))
    # Frequency array position n-1 describes source interval n-32, LP adds 64.
    return dict(index=np.arange(len(samples)-96,dtype=np.int64),
                sample=np.clip(filtered[95:],-(1<<23),(1<<23)-1),
                good=valid[95:] & ~clipped[95:])


def write_coefficients(directory):
    from pathlib import Path
    dest=Path(directory);dest.mkdir(parents=True,exist_ok=True)
    for name,values in zip(('fm_hilbert.bin','fm_lowpass.bin'),coefficients()):
        (dest/name).write_text(''.join(f'{int(v)&0x3ffff:018b}\n' for v in values))
