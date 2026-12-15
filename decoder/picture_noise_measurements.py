"""Measure pre-TBC variation, local ld-decode TBC and candidate passbands."""
import json,numpy as np
from scipy import signal
from pathlib import Path
from decoder.diagnose_picture_noise import spectrum
p=Path('tmp/picture-noise');a=np.load(p/'baseline.npz');rows=a['roi_rows'];pos=a['positions'][rows,392]
raw=np.stack([a['deemphasis'][int(k//256):int(k//256)+558] for k in pos])/4096
j=json.load(open('tmp/obs-review/lightyears.tbc.json'));v=j['videoParameters'];t=np.memmap('tmp/obs-review/lightyears.tbc',dtype='<u2',mode='r',shape=(720,263,910))
ld=(np.array(t[332,26:41,392:592],float)-v['blanking16bIre'])/((v['white16bIre']-v['black16bIre'])/100)
result=dict(pre_tbc_deemphasis_uniform_40msps=spectrum(raw,40e6),ld_tbc_composite_approx_same_sky=spectrum(ld),note='Approximate spatial match; field332 rows26..40 columns392..591. Metadata black0IRE/white100IRE scale. Not exact sample alignment.')
freqs=np.array([1,3,3.58,4,4.2,4.5,5])*1e6;response={}
for cutoff in [5.2e6,4.5e6,4.2e6]:
 l=np.floor(signal.firwin(129,cutoff,fs=40e6,window=('kaiser',8))*131072+.5);l[64]+=131072-l.sum()
 _,h=signal.freqz(l/131072,worN=freqs,fs=40e6)
 response[str(cutoff)]={str(f/1e6):float(20*np.log10(abs(g))) for f,g in zip(freqs,h)}
result['filter_response_db']=response
(p/'additional-stages.json').write_text(json.dumps(result,indent=2))
