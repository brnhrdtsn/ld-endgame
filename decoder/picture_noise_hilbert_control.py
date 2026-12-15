"""Offline FFT-Hilbert control on the saved matched sky excerpt."""
import numpy as np,json
from scipy import signal
from decoder.rf_conditioning import read_lds,condition
from decoder.fixed_video_fm import coefficients,ZERO,SCALE
from decoder.diagnose_picture_noise import sample,spectrum
from decoder.fixed_deemphasis import Filter
from decoder.fixed_ntsc_comb import separate
from pathlib import Path
o=Path('tmp/picture-noise');a=np.load(o/'baseline.npz');r=json.load(open(o/'report.json'));codes=read_lds(r['source'],r['start_sample'],r['samples']);rf=condition(codes);h,l=coefficients()
phase=np.unwrap(np.angle(signal.hilbert(rf['sample'].astype(float))))
v=(np.diff(phase)*2**24/(2*np.pi)-ZERO)*SCALE/2**20
fm=np.floor(signal.convolve(v,l/131072,mode='same',method='fft')+.5).astype(np.int64)[:len(a['fm'])]
g=a['fm_good'];f=Filter('NTSC');d=np.array([f.step(int(x),bool(ok))[0] for x,ok in zip(fm,g)],np.int64)
x=sample(d,a['positions']);good=np.ones(x.shape,bool);pairs=a['descriptors'][:,6].astype(bool);c=separate(x,good,pairs);roi=(a['roi_rows'],slice(392,592))
result={'scope':'Offline FFT analytic-signal control, same conditioned RF and original 5.2MHz FIR; no repaired intervals in selected source excerpt. Edges excluded by sky ROI. Not synthesizable.', 'fm_sky':spectrum(sample(fm,a['positions'])[roi]/4096),'fm_difference_sky':spectrum(sample(fm-a['fm'],a['positions'])[roi]/4096),'comb_y_sky':spectrum(c['y'][roi]/4096)}
(o/'ideal-hilbert.json').write_text(json.dumps(result,indent=2));print(json.dumps(result,indent=2))
