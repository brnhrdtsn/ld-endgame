"""Offline detector experiment; displayed RGB and production RTL unchanged."""
import numpy as np
from decoder.ivtc_candidate import luma,tile_peak

def colour_comb_score(frame,chroma_threshold=12):
    rgb=np.asarray(frame,np.int32);y=luma(rgb).astype(np.int32)
    # Shift/add-only components, with half-amplitude colour differences.
    x=np.stack([y,(rgb[...,2]-y+1)>>1,(rgb[...,0]-y+1)>>1],-1)
    aa,a,b,c,cc=x[:-4],x[1:-3],x[2:-2],x[3:-1],x[4:]
    t=np.array([9,chroma_threshold,chroma_threshold])
    mask=np.any(((((b-a)>t)&((b-c)>t))|(((b-a)<-t)&((b-c)<-t)))
                &(np.abs(aa+4*b+cc-3*(a+c))>6*t),axis=-1)
    return tile_peak(mask[:-2]&mask[1:-1]&mask[2:])
