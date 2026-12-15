"""Per-line absolute burst reference at 4*fsc, independent of fixture truth."""
from dataclasses import dataclass
import numpy as np


@dataclass
class BurstReference:
    phase: np.ndarray
    amplitude: np.ndarray
    residual: np.ndarray
    good: np.ndarray


def measure(composite, valid):
    x=np.asarray(composite,float); good=np.asarray(valid,bool)
    if x.ndim!=2 or x.shape[1]!=910 or not len(x) or good.shape!=x.shape:
        raise ValueError('expected matching N x 910 lines')
    gate=slice(84,104)
    good=good & np.isfinite(x)
    angle=np.arange(910)*np.pi/2
    basis=np.column_stack((np.sin(angle[gate]),np.cos(angle[gate]),np.ones(20)))
    samples=np.where(good[:,gate],x[:,gate],0)
    fit=np.linalg.lstsq(basis,samples.T,rcond=None)[0].T
    amplitude=np.hypot(fit[:,0],fit[:,1])
    phase=np.arctan2(fit[:,1],fit[:,0])
    residual=np.sqrt(np.mean((samples-fit@basis.T)**2,axis=1))
    qualified=good[:,gate].all(axis=1)&(amplitude>=8)&(residual<=amplitude/4)
    return BurstReference(phase,amplitude,residual,qualified)
