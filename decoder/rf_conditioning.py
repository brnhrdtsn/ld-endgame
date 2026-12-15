"""Provisional NTSC RF band isolation, before FM; 40 MSPS only."""
from pathlib import Path
import numpy as np
from scipy import signal
from decoder.fixed_video_fm import demodulate_centered_q4

TAPS=97
DELAY=TAPS//2

def coefficients():
    return np.floor(signal.firwin(TAPS,[3.7e6,13.8e6],pass_zero=False,
                                  window=('kaiser',6),fs=40e6)*131072+.5).astype(np.int64)

def condition(codes,good=None):
    codes=np.asarray(codes)
    if codes.ndim!=1 or len(codes)<TAPS or np.any(codes<0) or np.any(codes>1023) or np.any(codes!=np.floor(codes)):
        raise ValueError('need unsigned 10-bit RF samples')
    good=np.ones(len(codes),bool) if good is None else np.asarray(good,bool)
    if good.shape!=codes.shape: raise ValueError('good shape')
    h=coefficients()
    x=np.where(good,2*codes.astype(np.int64)-1023,0)
    y=(np.convolve(x,h,'full')[:len(x)]+4096)>>13
    ok=np.convolve(good.astype(np.int64),np.ones(TAPS,np.int64),'full')[:len(x)]==TAPS
    ok &= (y>=-65536)&(y<=65535)
    return dict(sample=np.clip(y[DELAY:],-65536,65535),good=ok[DELAY:],index=np.arange(len(codes)-DELAY))

def demodulate(codes,good=None):
    rf=condition(codes,good)
    return demodulate_centered_q4(rf['sample'],rf['good'])

def write_coefficients(directory):
    p=Path(directory);p.mkdir(parents=True,exist_ok=True)
    (p/'rf_bandpass.bin').write_text(''.join(f'{int(x)&0x3ffff:018b}\n' for x in coefficients()))

def read_lds(path,start,count):
    """Read a bounded four-sample-aligned slice; never load an entire capture."""
    if start<0 or count<=0 or start%4 or count%4: raise ValueError('four-sample alignment required')
    with Path(path).open('rb') as stream:
        stream.seek(start//4*5);blob=stream.read(count//4*5)
    if len(blob)!=count//4*5: raise ValueError('short RF excerpt')
    b=np.frombuffer(blob,dtype=np.uint8).astype(np.uint16).reshape(-1,5)
    return np.column_stack((b[:,0]*4+(b[:,1]>>6),((b[:,1]&63)<<4)+(b[:,2]>>4),
                           ((b[:,2]&15)<<6)+(b[:,3]>>2),((b[:,3]&3)<<8)+b[:,4])).ravel()
