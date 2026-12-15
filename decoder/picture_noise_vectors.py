"""Prepare bounded current-RTL sky replay after diagnose_picture_noise."""
from pathlib import Path
import numpy as np
from decoder.rf_conditioning import read_lds,write_coefficients
from decoder.fixed_video_fm import write_coefficients as fm_coefficients

def run():
 p=Path('tmp/picture-noise');n=380000
 np.savetxt(p/'capture.rf',read_lds('tmp/lightyears-check/lightyears-60s.lds',222500000,n),fmt='%03x')
 with np.load(p/'baseline.npz') as a:
  np.savetxt(p/'capture.fm',(a['fm'][:n-144]&0xffffff)|(a['fm_good'][:n-144].astype(np.int64)<<24),fmt='%07x')
 write_coefficients(p);fm_coefficients(p)
 (p/'coefficients.bin').write_bytes(Path('tmp/resampler-vectors/coefficients.bin').read_bytes())
if __name__=='__main__':run()
