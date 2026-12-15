"""Integer colour oracle: Q12 Y/C, 16-bit phase, Q16 oscillator/RGB, Q17 FIR."""
import numpy as np
from scipy import signal, ndimage
from decoder.fixed_burst import measure, ANGLES, wrap
from decoder.fixed_ntsc_comb import convolution
from decoder.ntsc_rgb import FS


def rounded(value,bits):
    # Round nearest; exact ties toward positive infinity, including negatives.
    return (value+(1<<(bits-1))) >> bits


def oscillator(phase):
    """16 rotation steps; Q20 internal and Q16 sine/cosine, computed once/line."""
    z=wrap(phase); sign=1
    if z>16384: z-=32768; sign=-1
    elif z< -16384: z+=32768; sign=-1
    x,y=636751,0  # inverse CORDIC gain, Q20; no runtime trig
    for shift,angle in enumerate(ANGLES):
        if z>=0: x,y,z=x-(y>>shift),y+(x>>shift),z-angle
        else: x,y,z=x+(y>>shift),y-(x>>shift),z+angle
    return max(-65536,min(65536,rounded(sign*y,4))),max(-65536,min(65536,rounded(sign*x,4)))


def coefficients():
    k=np.floor(signal.firwin(33,1_000_000,fs=FS,window=('kaiser',6))*131072+.5).astype(np.int64)
    k[16]+=131072-k.sum()
    return k


def matrix(black_ire):
    if black_ire not in (0,7.5): raise ValueError('select explicit 0/7.5 IRE setup')
    scale=100-black_ire
    return np.floor(np.array([1/scale,1/(.877*scale),1/(.493*scale),
        -.299/(.587*.877*scale),-.114/(.587*.493*scale)])*(1<<24)+.5).astype(np.int64)


def decode(y,c,composite,valid,*,black_ire=7.5):
    arrays=[np.asarray(a) for a in (y,c,composite)]
    if any(not np.issubdtype(a.dtype,np.signedinteger) for a in arrays): raise ValueError('signed integer Q12 input required')
    y,c,x=[a.astype(np.int64) for a in arrays]; good=np.asarray(valid,bool)
    if x.ndim!=2 or x.shape[1]!=910 or not len(x) or any(a.shape!=x.shape for a in (y,c,good)): raise ValueError('line shape')
    if np.any(x<-(1<<23)) or np.any(x>=(1<<23)): raise ValueError('composite signed 24-bit range')
    if any(np.any(a<-(1<<31)) or np.any(a>=(1<<31)) for a in (y,c)): raise ValueError('Y/C signed 32-bit range')
    measurements=[measure(row[84:104],g[84:104]) for row,g in zip(x,good)]
    phase=np.array([m['phase'] for m in measurements],np.int64)
    burst_good=np.array([m['good'] for m in measurements],bool)
    sc=np.array([oscillator(p) for p in phase],np.int64)
    s,co=sc[:,0],sc[:,1]
    # Exact 4*fsc quarter-turn stepping; no per-pixel oscillator or phase drift.
    sin=np.stack((s,co,-s,-co),axis=1)[:,np.arange(910)%4]
    cos=np.stack((co,-s,-co,s),axis=1)[:,np.arange(910)%4]
    safe=np.where(good,c,0)
    mixed_u=rounded(-2*safe*sin,16); mixed_v=rounded(-2*safe*cos,16)
    u=rounded(convolution(mixed_u,coefficients()),17)
    v=rounded(convolution(mixed_v,coefficients()),17)
    support=ndimage.convolve1d(good.astype(np.int16),np.ones(33,np.int16),axis=1,mode='constant')==33
    valid_colour=support&burst_good[:,None]
    u=np.where(valid_colour,u,0); v=np.where(valid_colour,v,0)
    my,mr,mb,mgv,mgu=matrix(black_ire)
    base=(np.where(good,y,0)-int(black_ire*4096))*my
    rgb=np.stack((rounded(base+v*mr,20),rounded(base+v*mgv+u*mgu,20),rounded(base+u*mb,20)),axis=-1)
    return dict(rgb=rgb,valid=valid_colour,luma_valid=good,u=u,v=v,phase=phase,burst_good=burst_good)
