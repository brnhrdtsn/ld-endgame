"""Audit actual reference exports, default NR and final chroma on same TBC."""
import hashlib,json,subprocess
from pathlib import Path
import numpy as np
from scipy.signal import detrend
from decoder.fixed_ntsc_rgb import decode
from decoder.diagnose_picture_noise import spectrum


def run():
    out=Path('tmp/reference-filter-audit'); out.mkdir(exist_ok=True)
    tool=Path('tmp/ld-decode-run/tools/ld-chroma-decoder.exe').resolve()
    report={}
    for scene,folder,meta,stem,frame,roi in [
        ('sky','obs-review','lightyears.tbc.json','lightyears',167,(slice(26,41),slice(392,592))),
        ('text','ld-decode-run','text-vbi.json','text',16,(slice(30,65),slice(300,650)))]:
        metadata=Path('tmp')/folder/meta; data=json.loads(metadata.read_text()); v=data['videoParameters']
        base=np.fromfile(f'tmp/identical-tbc-comb/{scene}-ntsc2d.yuv',dtype='<u2').reshape(3,525,910)
        commands=[]; equality={}
        for name in ['defaults','precise_rate']:
            m=metadata
            if name=='precise_rate':
                data['videoParameters']['sampleRate']=315e6/22
                m=out/f'{scene}-precise.json'; m.write_text(json.dumps(data))
            dest=out/f'{scene}-{name}.yuv'
            cmd=[str(tool),'-f','ntsc2d','-t','1','-p','yuv','--4fsc','-s',str(frame),'-l','1','--input-json',str(m),str(Path('tmp')/folder/(stem+'.tbc')),str(dest)]
            with (out/f'{scene}-{name}.log').open('wb') as log:
                subprocess.run(cmd,stdout=log,stderr=log,check=True)
            a=np.fromfile(dest,dtype='<u2').reshape(base.shape)
            equality[name]=dict(exact=bool(np.array_equal(a,base)),max_code_difference=int(np.max(abs(a.astype(int)-base.astype(int)))))
            commands.append(cmd)
        source=np.load(f'tmp/identical-tbc-comb/{scene}-ld_ntsc2d.npz')
        valid=np.ones(source['x'].shape,bool)
        common=decode(source['y'],source['c'],source['x'],valid)
        scale=(v['white16bIre']-v['black16bIre'])/((v['white16bIre']-v['blanking16bIre'])/100)
        uv=[]
        for plane,k in [(1,.886*.49211104112248356),(2,.701*.8772832199381787)]:
            uv.append((base[plane,::2].astype(float)-32768)*scale*k/(112*256))
        def rms(a):return float(np.std(detrend(a[roi],axis=1)))
        report[scene]=dict(exports=equality,commands=commands,
            common_rgb_uv_rms_ire=[rms(common[k]/4096) for k in ['u','v']],
            reference_final_uv_rms_ire=[rms(a) for a in uv],
            note='Same reference separated Y/C; different burst tracking/demodulation/filtering, not filter-only attribution')
    ours=np.load('tmp/picture-noise/baseline.npz')
    ref=np.load('tmp/identical-tbc-comb/sky-our_adaptive.npz')
    report['sky_tbc_stage']={
        'our_pipeline':spectrum(ours['composite'][ours['roi_rows'],392:592]/4096),
        'reference_pipeline':spectrum(ref['x'][26:41,392:592]/4096),
        'caveat':'Same selected scene region from earlier audits, not sample-exact cross-pipeline registration; includes chroma and texture, not clean-truth noise.'}
    paths=[Path(__file__),tool,Path('tmp/ld-decode-run/package/lddecode/core.py'),Path('tmp/identical-tbc-comb/comb.cpp')]
    report['sha256']={str(p):hashlib.sha256(p.read_bytes()).hexdigest() for p in paths}
    Path('docs/reference-filter-audit.json').write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps({k:v for k,v in report.items() if k!='sha256'},indent=2))


if __name__=='__main__':run()
