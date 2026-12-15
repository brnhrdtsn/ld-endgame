"""Offline burst-referenced NTSC colour at 4*fsc; no FPGA/HDMI implementation."""
from dataclasses import dataclass
import numpy as np
from scipy import ndimage, signal
from decoder.ntsc_chroma_phase import measure

FS = 4 * (315e6 / 88)
TAPS = 33


@dataclass
class Colour:
    rgb: np.ndarray             # unclipped gamma-coded R',G',B'
    valid: np.ndarray           # luma and chroma support plus qualified burst
    luma_valid: np.ndarray
    u: np.ndarray              # 0.493(B'-Y'), in composite IRE
    v: np.ndarray              # 0.877(R'-Y'), in composite IRE
    phase: np.ndarray          # measured positive-sine burst phase, radians
    amplitude: np.ndarray
    burst_good: np.ndarray


def rgb_from_yuv(y, u, v, black_ire=7.5):
    if black_ire not in (0, 7.5):
        raise ValueError('select explicit 0 or 7.5 IRE setup')
    scale = 100 - black_ire
    yn = (y-black_ire)/scale
    r = yn + v/(.877*scale)
    b = yn + u/(.493*scale)
    g = yn - (.299*v/.877+.114*u/.493)/(.587*scale)
    return np.stack((r,g,b),axis=-1)


def decode(y, c, composite, valid, *, black_ire=7.5):
    """C=U sin(theta)+V cos(theta); burst=-A sin(theta).

    Fit each line independently: arbitrary acquisition phase and line-alternating
    burst are allowed. Weak/missing/bad burst kills colour immediately, with no
    stale hue holdover. No fixture coordinates, phase truth or RGB are inputs.
    """
    y,c,x = (np.asarray(a,float) for a in (y,c,composite))
    good=np.asarray(valid,bool)
    if x.ndim!=2 or x.shape[1]!=910 or not len(x) or any(a.shape!=x.shape for a in (y,c,good)):
        raise ValueError('expected matching N x 910 lines')
    good=good & np.isfinite(y) & np.isfinite(c) & np.isfinite(x)
    angle=np.arange(910)*np.pi/2
    burst=measure(x,good)
    phase,amplitude,burst_good=burst.phase,burst.amplitude,burst.good
    theta=angle[None,:]+phase[:,None]
    kernel=signal.firwin(TAPS,1_000_000,fs=FS,window=('kaiser',6))
    safe=np.where(good,c,0)
    u=ndimage.convolve1d(-2*safe*np.sin(theta),kernel,axis=1,mode='constant')
    v=ndimage.convolve1d(-2*safe*np.cos(theta),kernel,axis=1,mode='constant')
    support=ndimage.convolve1d(good.astype(np.int16),np.ones(TAPS,np.int16),axis=1,mode='constant')==TAPS
    colour_good=support & burst_good[:,None]
    # Explicit monochrome fallback, distinguishable through valid/burst_good.
    u=np.where(colour_good,u,0); v=np.where(colour_good,v,0)
    rgb=rgb_from_yuv(np.where(good,y,0),u,v,black_ire)
    return Colour(rgb,colour_good,good,u,v,phase,amplitude,burst_good)
