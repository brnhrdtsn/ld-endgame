"""Independent RGB-derived fixtures and synthetic RF-capture colour benchmark."""
import hashlib, json, struct, zlib
from pathlib import Path
import numpy as np
from scipy import ndimage
from decoder.ntsc_rgb import decode, rgb_from_yuv
from decoder.ntsc_rgb_fields import assemble_fields
from decoder.ntsc_rgb_fixture import bars
from decoder.fixed_ntsc_comb import separate


def png(path,rgb,valid):
    """Small lossless diagnostic RGB PNG; magenta marks missing/invalid pixels."""
    pixels=np.floor(np.clip(rgb,0,1)*255+.5).astype(np.uint8)
    pixels[~valid]=[255,0,255]
    h,w=pixels.shape[:2]
    def chunk(kind,data):
        return struct.pack('>I',len(data))+kind+data+struct.pack('>I',zlib.crc32(kind+data)&0xffffffff)
    raw=b''.join(b'\0'+row.tobytes() for row in pixels)
    Path(path).write_bytes(b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',w,h,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(raw))+chunk(b'IEND',b''))


def run():
    dest=Path('tmp/ntsc-rgb'); dest.mkdir(parents=True,exist_ok=True)
    report=dict(hardware_tested=False,rgb_rtl_implemented=False,
                input='captured RTL TBC pixels plus bit-exact verified integer comb model',
                production_picture_quality_gate_passed=False,ideal=[],rf={})
    for phase in (0,.37,2.1,-2.4):
        f=bars(phase=phase); good=np.ones(f['y'].shape,bool)
        comb=separate(np.floor(f['composite']*4096+.5).astype(np.int64),good,np.ones(len(good),bool))
        r=decode(comb['y']/4096,comb['c']/4096,f['composite'],comb['valid'])
        mask=f['interior']&r.valid; error=r.rgb[mask]-f['rgb'][mask]
        item=dict(phase=phase,pixels=int(mask.sum()),rgb_rms=float(np.sqrt(np.mean(error**2))),rgb_peak=float(abs(error).max()))
        assert item['rgb_peak']<.003,item
        report['ideal'].append(item)
        if phase==.37:
            png(dest/'rgb-bars.png',np.repeat(r.rgb[:,136:888],20,axis=0),np.repeat(r.valid[:,136:888],20,axis=0))
    for name in ('clean','damaged','detail'):
        f=np.load('tmp/connected-comb/'+name+'.npz')
        good=f['valid']; fixed=separate(np.floor(f['composite']*4096+.5).astype(np.int64),good,f['pairs'])
        r=decode(fixed['y']/4096,fixed['c']/4096,f['composite'],fixed['valid'])
        # Old diagnostic fixtures encode a*sin(burst_phase)+b*cos(burst_phase).
        # Their i/q names do NOT identify broadcast I/Q. Thus U=-a, V=-b.
        expected=rgb_from_yuv(f['y'],-f['i'],-f['q'])
        mask=f['interior']&r.valid
        mask=ndimage.minimum_filter1d(mask.astype(np.int8),33,axis=1,mode='constant').astype(bool)
        error=r.rgb[mask]-expected[mask]
        qe=np.stack((r.u+f['i'],r.v+f['q']),axis=-1)[mask]
        result=dict(pixels=int(mask.sum()),burst_lines=int(r.burst_good.sum()),
                    rgb_rms=float(np.sqrt(np.mean(error**2))),rgb_peak=float(abs(error).max()),
                    quadrature_rms_ire=float(np.sqrt(np.mean(qe**2))))
        result['input_sha256']=hashlib.sha256(Path('tmp/connected-comb/'+name+'.npz').read_bytes()).hexdigest()
        result['rgb_rms_regression_bound']=.03 if name=='damaged' else .005
        assert result['pixels']>50000 and result['rgb_rms']<result['rgb_rms_regression_bound'],result
        assert result['rgb_peak']<(.5 if name=='damaged' else .15),result
        fields=assemble_fields(r.rgb,r.valid,f['descriptors'])
        result['fields']=[]
        for (field,parity),frame in fields.items():
            filename=f'{name}-field-{field:x}-{parity}.png'
            png(dest/filename,frame['rgb'],frame['valid'])
            result['fields'].append(dict(field=field,parity=parity,lines=len(frame['seen']),valid_pixels=int(frame['valid'].sum()),image=filename))
        np.savez_compressed(dest/(name+'.npz'),rgb=r.rgb,valid=r.valid,burst_good=r.burst_good,phase=r.phase,
                            source_index=f['source_index'],source_phase=f['source_phase'],descriptors=f['descriptors'])
        report['rf'][name]=result
    (dest/'report.json').write_text(json.dumps(report,indent=2)+'\n'); print(json.dumps(report,indent=2))


if __name__=='__main__': run()
