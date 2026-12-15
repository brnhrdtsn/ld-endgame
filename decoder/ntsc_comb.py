"""Floating NTSC 2D Y/C reference at 4*fsc; no RGB or RTL implementation."""
from dataclasses import dataclass
import numpy as np
from scipy import signal, ndimage

FS=4*(315e6/88)
TAPS=33
RADIUS=TAPS//2


def filters():
    n=np.arange(TAPS)-RADIUS
    band=2*signal.firwin(TAPS,1_000_000,fs=FS,window=('kaiser',6))*np.cos(n*np.pi/2)
    # Exact DC rejection and unity carrier response; preserve even symmetry.
    band[RADIUS]-=band.sum()
    band/=np.sum(band*np.cos(n*np.pi/2))
    low=signal.firwin(17,1_000_000,fs=FS,window=('kaiser',6))
    return band,low


@dataclass
class Separated:
    y: np.ndarray
    c: np.ndarray
    valid: np.ndarray
    comb_weight: np.ndarray
    eligible: np.ndarray


def separate(composite, valid, pair_allowed, *, mode='adaptive2d'):
    """Rows are ordered 910-pixel lines with already-corrected burst phase.

    pair_allowed[r] must come from qualified descriptors for rows r-1/r.
    This is a spatial, centered reference (16-pixel lookahead), not 3D filtering.
    Returned Y+C reconstructs each valid center pixel. No concealed support.
    """
    x=np.asarray(composite,dtype=float); good=np.asarray(valid,dtype=bool)
    pairs=np.asarray(pair_allowed,dtype=bool)
    if x.ndim!=2 or x.shape[1]!=910 or x.shape[0]<1 or good.shape!=x.shape or pairs.shape!=(x.shape[0],):
        raise ValueError('expected N x 910 pixels/validity and N pair flags')
    if mode not in ('notch','comb2d','adaptive2d'): raise ValueError('unknown separation mode')
    if np.any(good & ~np.isfinite(x)): raise ValueError('nonfinite valid samples')
    safe=np.where(good,x,0.)
    band,low=filters()
    horizontal=ndimage.convolve1d(safe,band,axis=1,mode='constant',cval=0.)
    support=ndimage.convolve1d(good.astype(np.int16),np.ones(TAPS,dtype=np.int16),axis=1,mode='constant',cval=0)==TAPS
    eligible=pairs.copy(); eligible[0]=False
    # Descriptor contracts require a complete valid line, not merely a valid window.
    whole=np.all(good,axis=1)
    eligible[1:] &= whole[1:] & whole[:-1]
    previous=np.vstack((horizontal[:1],horizontal[:-1]))
    vertical=(horizontal-previous)/2
    weight=np.broadcast_to(eligible[:,None],x.shape).astype(float).copy()
    if mode=='notch': weight[:]=0
    elif mode=='adaptive2d':
        coarse=ndimage.convolve1d(safe,low,axis=1,mode='constant',cval=0.)
        difference=np.abs(coarse-np.vstack((coarse[:1],coarse[:-1])))
        cost=ndimage.uniform_filter1d(difference,9,axis=1,mode='constant',cval=0.)
        # Prototype tunable heuristic: full comb below 2 IRE, notch above 6 IRE.
        weight*=np.clip((6.-cost)/4.,0.,1.)
    weight[~support]=0
    c=horizontal+weight*(vertical-horizontal)
    y=safe-c
    y[~support]=np.nan; c[~support]=np.nan
    return Separated(y,c,support,weight,eligible)
