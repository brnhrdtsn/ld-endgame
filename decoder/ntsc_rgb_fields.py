"""Diagnostic field rasters with explicit holes; no deinterlacing."""
import numpy as np


def assemble_fields(rgb, valid, descriptors, *, first_slot=21, rows=240, crop=(136,888)):
    """Diagnostic field rasters; gaps stay invalid. No weave/deinterlacing/scaling."""
    rgb=np.asarray(rgb); valid=np.asarray(valid,bool); d=np.asarray(descriptors)
    if rgb.shape!=valid.shape+(3,) or d.shape!=(len(rgb),7):
        raise ValueError('pixel/descriptor shape mismatch')
    result={}
    for k,tag in enumerate(d):
        line,field,slot,parity,known,line_good,pair=map(int,tag)
        if not known or not first_slot<=slot<first_slot+rows:
            continue
        key=(field,parity)
        if key not in result:
            result[key]=dict(rgb=np.zeros((rows,crop[1]-crop[0],3)),valid=np.zeros((rows,crop[1]-crop[0]),bool),seen=set())
        frame=result[key]; row=slot-first_slot
        if row in frame['seen']: raise ValueError('duplicate field slot')
        frame['seen'].add(row)
        frame['rgb'][row]=rgb[k,crop[0]:crop[1]]
        frame['valid'][row]=valid[k,crop[0]:crop[1]] & bool(line_good)
    return result
