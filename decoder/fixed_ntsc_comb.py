"""Q12 pixels, Q17 FIR coefficients, Q12 adaptive weight; exact integer oracle."""
import numpy as np
from numpy.lib.stride_tricks import sliding_window_view
from decoder.ntsc_comb import filters


def coefficients():
    b,l=filters()
    b=np.floor(b*131072+.5).astype(np.int64); l=np.floor(l*131072+.5).astype(np.int64)
    b[16]-=b.sum(); l[8]+=131072-l.sum()
    return b,l


def convolution(x,k):
    n=len(k)//2
    return np.sum(sliding_window_view(np.pad(x,((0,0),(n,n))),len(k),axis=1)*k,axis=-1)


def separate(x,good,pairs,mode=2):
    x=np.asarray(x,dtype=np.int64); good=np.asarray(good,bool); pairs=np.asarray(pairs,bool)
    if x.ndim!=2 or x.shape[1]!=910 or good.shape!=x.shape or pairs.shape!=(len(x),): raise ValueError('line shape')
    safe=np.where(good,x,0); b,l=coefficients()
    h=(convolution(safe,b)+65536)//131072; low=(convolution(safe,l)+65536)//131072
    valid=convolution(good.astype(np.int64),np.ones(33,np.int64))==33
    prev_h=np.vstack((np.zeros((1,910),np.int64),h[:-1]))
    prev_low=np.vstack((np.zeros((1,910),np.int64),low[:-1]))
    eligible=pairs.copy(); eligible[0]=False; whole=good.all(axis=1)
    eligible[1:] &= whole[1:] & whole[:-1]
    cost=convolution(abs(low-prev_low),np.ones(9,np.int64))
    weight=np.clip((9*6*4096-cost+18)//36,0,4096) if mode==2 else np.full(x.shape,4096 if mode==1 else 0,np.int64)
    weight=np.where(eligible[:,None]&valid,weight,0)
    c=h-(weight*(h+prev_h)+4096)//8192
    y=safe-c
    return dict(y=y,c=c,valid=valid,weight=weight,h=h,low=low)
