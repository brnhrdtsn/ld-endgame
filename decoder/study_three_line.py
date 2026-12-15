"""Bounded real-field and synthetic evaluation of offline three-line comb."""
import json
from pathlib import Path
import numpy as np
from PIL import Image, ImageDraw
from decoder.adaptive_three_line import separate_three
from decoder.fixed_ntsc_comb import separate
from decoder.fixed_ntsc_rgb import decode
from decoder.diagnose_picture_noise import spectrum


def run():
    out = Path('tmp/three-line-study'); out.mkdir(parents=True, exist_ok=True)
    results = {}
    modes = {'current': separate, 'three_line': separate_three,
             'three_line_five_tap': lambda x,g,p: separate_three(x,g,p,five_tap=True)}
    for scene, roi in [('sky',(slice(26,41),slice(392,592))),
                       ('text',(slice(30,65),slice(300,650)))]:
        x = np.load(f'tmp/identical-tbc-comb/{scene}-our_adaptive.npz')['x']
        good = np.ones_like(x, bool); pairs = np.ones(len(x), bool); pairs[0] = False
        stats = {}; panel = Image.new('RGB',(1920,508),'white')
        for col,(name,fn) in enumerate(modes.items()):
            a = fn(x,good,pairs)
            assert np.array_equal(a['y']+a['c'], x)
            stats[name] = spectrum(a['y'][roi]/4096)
            rgb = decode(a['y'],a['c'],x,a['valid'])['rgb']
            pixels = np.clip((rgb[21:261,152:872]*255+32768)//65536,0,255).astype('uint8')
            im = Image.fromarray(pixels).resize((640,480),Image.Resampling.NEAREST)
            panel.paste(im,(640*col,28)); ImageDraw.Draw(panel).text((640*col+10,7),name,fill='black')
        panel.save(out/f'{scene}.png'); results[scene] = stats
    # Known truth: coherent horizontal detail, chroma, vertical edges and diagonals.
    r,t = np.indices((12,910)); carrier = np.cos(np.pi*t/2)*(-1.)**r
    fixtures = {
        'flat_chroma': (np.full(t.shape,50.),20*carrier),
        'fine_luma': (50+20*np.cos(np.pi*t/2),np.zeros(t.shape)),
        'horizontal_edge': (np.where(r<6,20.,80.),10*carrier),
        'diagonal_edge': (np.where(t<400+4*r,20.,80.),10*carrier),
        'alternating_luma': (50+20*(-1.)**r*np.cos(np.pi*t/2),np.zeros(t.shape)),
    }
    synthetic = {}
    for label,(y,c) in fixtures.items():
        x = np.rint((y+c)*4096).astype('int64'); good = np.ones_like(x,bool)
        pairs = np.ones(len(x),bool); pairs[0] = False; stats = {}
        for name,fn in modes.items():
            a=fn(x,good,pairs); roi=(slice(1,-1),slice(32,-32))
            stats[name] = {'y_rmse_ire':float(np.sqrt(np.mean((a['y'][roi]/4096-y[roi])**2))),
                           'c_rmse_ire':float(np.sqrt(np.mean((a['c'][roi]/4096-c[roi])**2)))}
            assert np.array_equal(a['y']+a['c'],x)
        synthetic[label]=stats
    # Descriptor and missing-line isolation: poison a forbidden neighbour.
    rng=np.random.default_rng(42); x=rng.integers(-10000,300000,(8,910),dtype=np.int64)
    good=np.ones_like(x,bool); pairs=np.ones(8,bool); pairs[0]=False; pairs[4]=False
    a=separate_three(x,good,pairs); poisoned=x.copy(); poisoned[4]+=1000000
    b=separate_three(poisoned,good,pairs)
    assert np.array_equal(a['c'][3],b['c'][3])
    good[4,400]=False; pairs[4]=True
    a=separate_three(x,good,pairs); b=separate_three(poisoned,good,pairs)
    assert np.array_equal(a['c'][3],b['c'][3])
    assert not a['next_weight'][3].any() and not a['previous_weight'][5].any()
    assert not a['previous_weight'][0].any() and not a['next_weight'][-1].any()
    report=dict(real=results,synthetic=synthetic,checks='Y+C exact; field boundary, invalid neighbour and first/last line isolation pass',scope='Offline only; same TBC and RGB; no RTL change')
    Path('docs/three-line-study.json').write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps(report,indent=2))


if __name__ == '__main__':
    run()
