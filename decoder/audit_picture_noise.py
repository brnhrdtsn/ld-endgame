"""Bind bounded RTL sky capture to the offline noise-stage diagnostic."""
from pathlib import Path
import hashlib,json,re
import numpy as np
from decoder.diagnose_picture_noise import spectrum

def run():
 p=Path('tmp/picture-noise');log=(p/'rtl.log').read_text()
 assert 'PASS: noise stage RTL' in log and '** Fatal:' not in log
 d=np.loadtxt(p/'pixels.txt',dtype=np.int64);assert d.shape==(3000,10)
 assert np.all(d[:,0]==222746095) and np.all(d[:,7:9]==1)
 assert len(np.unique((d[:,2]-26)*200+d[:,3]-392))==3000
 z=np.load(p/'baseline.npz');a=np.empty((15,200,3),float);a[d[:,2]-26,d[:,3]-392]=d[:,4:7]/65536
 oracle=z['rgb'][z['roi_rows'],392:592]/65536
 y=a@np.array([.299,.587,.114])*92.5+7.5
 r=dict(status='CURRENT_RTL_SKY_CAPTURE_PASS',pixels=len(d),fm_samples=int(re.search(r'PASS: noise stage RTL FM=(\d+)',log)[1]),rtl_rgb_luma=spectrum(y),software_rgb_difference_rms=float(np.sqrt(np.mean((a-oracle)**2))),software_rgb_difference_max=float(abs(a-oracle).max()),scope='Actual current RF-to-RGB RTL with repair and threshold1507052. Software controller may differ; report comparison rather than assuming equivalence. No HDMI/bob/capture included.')
 r['pixel_sha256']=hashlib.sha256((p/'pixels.txt').read_bytes()).hexdigest()
 (p/'rtl-analysis.json').write_text(json.dumps(r,indent=2));print(json.dumps(r,indent=2))
if __name__=='__main__':run()
