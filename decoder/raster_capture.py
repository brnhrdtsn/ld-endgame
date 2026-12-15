"""Format a previous real-RF RTL pixel capture for the continuous raster test."""
import argparse,json,hashlib
from pathlib import Path
import numpy as np
from PIL import Image
DEST=Path('tmp/video-raster')
def prepare():
    source=Path('tmp/rtl-screenshot/pixels.txt')
    a=np.loadtxt(source,dtype=np.int64)
    if a.shape!=(240*752,10) or len(np.unique(a[:,0]))!=1:raise ValueError('Need one complete RTL field')
    if not np.all(a[:,0]==40013830) or not np.all(a[:,1]==0):raise ValueError('Replay expects concert field 40013830, parity 0')
    index=(a[:,2]-21)*752+a[:,3]-136
    if not np.array_equal(np.sort(index),np.arange(240*752)):raise ValueError('Field coordinate holes/duplicates')
    rgb=((np.clip(a[:,4:7],0,65536)*255+32768)>>16).astype(np.int64)
    packed=np.empty(240*752,np.int64)
    packed[index]=(a[:,7]<<25)|(a[:,8]<<24)|(rgb[:,0]<<16)|(rgb[:,1]<<8)|rgb[:,2]
    DEST.mkdir(parents=True,exist_ok=True);np.savetxt(DEST/'real-field.hex',packed,fmt='%07x')
    (DEST/'source.json').write_text(json.dumps(dict(pixel_source=str(source),pixel_sha256=hashlib.sha256(source.read_bytes()).hexdigest(),
        field=int(a[0,0]),parity=int(a[0,1]),software_decode=False),indent=2)+'\n')
def render():
    log=(DEST/'real.log').read_text()
    if 'PASS: real RTL field' not in log or '** Fatal:' in log:raise ValueError('Raster replay did not pass')
    a=np.loadtxt(DEST/'raster.hex',dtype=np.int64,converters=lambda x:int(x,16))
    if a.shape!=(640*480,):raise ValueError('Incomplete raster')
    rgb=np.stack((a>>16,(a>>8)&255,a&255),axis=-1).astype(np.uint8).reshape(480,640,3)
    Image.fromarray(rgb).save(DEST/'fpga-continuous-raster.png')
if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('action',choices=['prepare','render'])
    prepare() if p.parse_args().action=='prepare' else render()
