# SPDX-License-Identifier: GPL-3.0-or-later
# Adapted from ld-decode-tools comb.cpp:
# Copyright (C) 2018 Chad Page; 2018-2019 Simon Inns;
# 2020-2021 Adam Sampson; 2021 Phillip Blucas.
# Distributed under GNU GPL version 3 or later, WITHOUT ANY WARRANTY.
# See experiments/comb3d/COPYING for the license.
"""Vectorized port of ld-decode's classical adaptive NTSC3D candidate search.

Values use TBC encoded levels. This is an offline reference, not fixed-point RTL.
It deliberately preserves the original candidate order, bonuses and phase rules.
"""
from dataclasses import dataclass
import numpy as np

@dataclass
class Geometry:
    active_start: int = 134
    active_end: int = 894
    first_line: int = 40
    last_line: int = 525
    ire_scale: float = 331.0
    adapt_threshold: float = 1.0
    chroma_weight: float = 1.0

def bandpass(raw, cfg):
    b=np.zeros(raw.shape,float)
    b[...,2:-2]=(raw[...,2:-2]-(raw[...,:-4]+raw[...,4:])*.5)*.5
    b[...,:cfg.active_start]=0;b[...,cfg.active_end:]=0
    b[...,:cfg.first_line,:]=0;b[...,cfg.last_line:,:]=0
    return b

def shift(a,dy=0,dx=0):
    """Result[y,x]=a[y+dy,x+dx], with zero outside the array."""
    h,w=a.shape;out=np.zeros_like(a)
    y0=max(0,-dy);y1=min(h,h-dy);x0=max(0,-dx);x1=min(w,w-dx)
    if y1>y0 and x1>x0:out[y0:y1,x0:x1]=a[y0+dy:y1+dy,x0+dx:x1+dx]
    return out

def spatial(b,cfg):
    prev=shift(b,-2);nxt=shift(b,2)
    def weight(other):
        v=abs(abs(b)-abs(other))+abs(abs(shift(b,dx=-1))-abs(shift(other,dx=-1)))
        v-=(abs(b)+abs(shift(other,dx=-1)))*.1
        return np.clip(1-v/(45*cfg.ire_scale),0,1)
    kp=weight(prev);kn=weight(nxt);valid=(kp>0)|(kn>0)
    kp0=kp.copy();kn0=kn.copy()
    kp=np.where(valid&(kn0>3*kp0),0,kp);kn=np.where(valid&(kp0>3*kn0),0,kn)
    scale=np.where(valid,np.maximum(1,2/np.maximum(kp+kn,1e-100)),1)
    fallback=(abs(abs(prev)-abs(nxt))-abs((prev+nxt)*.2))<=0
    kp=np.where(~valid&fallback,1,kp);kn=np.where(~valid&fallback,1,kn)
    c=((b-prev)*kp*scale+(b-nxt)*kn*scale)*.25
    c[:cfg.first_line]=0;c[cfg.last_line:]=0;c[:,:cfg.active_start]=0;c[:,cfg.active_end:]=0
    return c

def line_phase(ids,height):
    y=np.arange(height);field_ids=np.asarray(ids)[y%2]
    positive=(field_ids==1)|(field_ids==4)
    return np.where((y//2)%2==0,positive,~positive)

def weave(fields):
    f,h,w=fields.shape;assert f%2==0
    result=np.empty((f//2,h*2-1,w),fields.dtype)
    result[:,::2]=fields[::2];result[:,1::2]=fields[1::2,:-1]
    return result

class Reference:
    def __init__(self,fields,phase_ids,cfg=None):
        if len(fields)!=len(phase_ids) or not np.isin(phase_ids,[1,2,3,4]).all():
            raise ValueError('One known NTSC colour phase ID (1..4) is required per field')
        self.raw=weave(np.asarray(fields,float));self.cfg=cfg or Geometry()
        self.ids=np.asarray(phase_ids).reshape(-1,2)
        self.band=bandpass(self.raw,self.cfg)
        self.c2=np.stack([spatial(b,self.cfg) for b in self.band])
        self.phase=np.stack([line_phase(ids,self.raw.shape[1]) for ids in self.ids])

    def frame(self,index):
        assert 0<index<len(self.raw)-1,'Need previous/current/next frames'
        cfg=self.cfg;raw=self.raw[index];b=self.band[index];c2=self.c2[index]
        h,w=raw.shape;yy=np.arange(h)[:,None];xx=np.arange(w)[None,:]
        phase=self.phase[index];same=phase==np.r_[False,phase[:-1]]
        best=np.full((h,w),np.inf);choice=np.zeros((h,w),np.uint8);sample=np.zeros((h,w))
        scores=[];ypenalties=[];cpenalties=[];eligibility=[]
        specs=[(0,0,-2,0),(0,0,2,0),(0,-2,0,-2),(0,2,0,-2),
               ('previous',-1,0,-4),('next',1,0,-4),(-1,0,0,-6),(1,0,0,-6)]
        for k,(frame,dy,dx,bonus) in enumerate(specs):
            if isinstance(frame,str):
                fi=np.where(same,index-1,index) if frame=='previous' else np.where(same,index,index+1)
            else:fi=np.full(h,index+frame)
            cy=np.clip(np.arange(h)+dy,0,h-1)
            candidate_raw=self.raw[fi,cy];candidate_c=self.c2[fi,cy];candidate_b=self.band[fi,cy]
            candidate_raw=shift(candidate_raw,dx=dx);candidate_c=shift(candidate_c,dx=dx);candidate_b=shift(candidate_b,dx=dx)
            phase_c=self.phase[fi,cy]
            allowed=((yy+dy)>=cfg.first_line)&((yy+dy)<cfg.last_line)&(yy>=cfg.first_line)&(yy<cfg.last_line)
            allowed=allowed&((xx+dx)>=1)&((xx+dx)<w-1)&(xx>=1)&(xx<w-1)
            allowed=allowed&(((2+2*phase[:,None]+xx)%4)==((2*phase_c[:,None]+xx+dx)%4))
            dy_value=abs((raw-c2)-(candidate_raw-candidate_c))
            dc_value=abs(c2+candidate_c)
            yp=(shift(dy_value,dx=-1)+dy_value+shift(dy_value,dx=1))/(3*cfg.ire_scale)
            cp=(.5*shift(dc_value,dx=-1)+dc_value+.5*shift(dc_value,dx=1))/(2*cfg.ire_scale)*.28
            score=np.where(allowed,yp+cp+bonus*cfg.adapt_threshold*cfg.chroma_weight,1000.)
            take=score<best;best=np.where(take,score,best);choice=np.where(take,k,choice);sample=np.where(take,candidate_b,sample)
            scores.append(score);ypenalties.append(yp);cpenalties.append(cp);eligibility.append(allowed)
        out=np.where(choice>=4,(b-sample)*.5,c2)
        active=(yy>=cfg.first_line)&(yy<cfg.last_line)&(xx>=cfg.active_start)&(xx<cfg.active_end)
        out=np.where(active,out,c2)
        return dict(c=out,choice=choice,score=best,active=active,temporal=active&(choice>=4),
                    scores=scores,y_penalties=ypenalties,c_penalties=cpenalties,eligibility=eligibility)
