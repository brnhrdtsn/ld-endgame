"""Align captured reference pre-TBC video to our existing RF trace."""
import json,hashlib
from pathlib import Path
import numpy as np
from scipy import signal
from decoder.diagnose_picture_noise import sample,spectrum
from decoder.fixed_video_fm import coefficients
from decoder.fixed_deemphasis import parameters


def run():
    folder=Path('tmp/reference-stage-capture');records=json.loads((folder/'fields.json').read_text())
    ours=np.load('tmp/picture-noise/baseline.npz');rows=ours['roi_rows'];positions=ours['positions'][rows,392:592]
    candidates=[r for r in records if r['readloc']==222681664]
    reports=[]
    for record,branch in [(r,b) for r in candidates for b in ['reference_output','reference_raw_our_post']]:
        data=np.load(folder/record['file'])
        # Cache concatenation trims blockcut=1024 from each input block.
        origin=record['readloc']+1024-222500000
        reference=(data['demod'].astype(float)-8100000)/(850000/70)
        if branch=='reference_raw_our_post':
            raw=(np.clip(data['demod_raw'].astype(float),1500000,30000000)-8100000)/(850000/70)
            _,low=coefficients();b0,b1,c,_=parameters('NTSC')
            reference=signal.lfilter([b0/131072,b1/131072],[1,-c/131072],signal.convolve(raw,low/131072,mode='same',method='fft'))
        current=ours['deemphasis']/4096
        # Use complete lines with sync for unique registration; not patch statistics.
        first=origin+20000;length=50000;template=current[first:first+length]
        lags=np.arange(-64,65);scores=[]
        for lag in lags:
            a=reference[first-origin+lag:first-origin+lag+length]
            scores.append(float(np.corrcoef(template,a)[0,1]))
        peak=int(np.argmax(scores));assert 0<peak<len(lags)-1
        ym,y0,yp=scores[peak-1:peak+2]
        fractional=.5*(ym-yp)/(ym-2*y0+yp);lag=float(lags[peak]+fractional)
        assert scores[peak]>.98
        # Secondary disjoint interval verifies alignment is not a one-window accident.
        second=first+100000
        ref_indices=np.arange(second,second+length)-origin+lag
        validation=float(np.corrcoef(current[second:second+length],np.interp(ref_indices,np.arange(len(reference)),reference))[0,1])
        assert validation>.98
        # Use the same polyphase resampler as ours, with only measured constant shift.
        ref_pos=positions-int(origin*256)+int(round(lag*256))
        assert ref_pos.min()//256>100 and ref_pos.max()//256<len(reference)-100
        composite=sample(np.rint(reference*4096).astype(np.int64),ref_pos)/4096
        ours_roi=ours['composite'][rows,392:592]/4096
        native_rows=[];reference_rows=[]
        for p in positions:
            start=int(np.ceil(p[0]/256));stop=int(np.floor(p[-1]/256))
            q=np.arange(start,stop)
            native_rows.append(current[q])
            reference_rows.append(np.interp(q-origin+lag,np.arange(len(reference)),reference))
        width=min(map(len,native_rows));native=np.array([r[:width] for r in native_rows]);ref_native=np.array([r[:width] for r in reference_rows])
        reports.append(dict(record=record,branch=branch,lag_samples=lag,fit_correlation=scores[peak],validation_correlation=validation,
            native_40msps_ours=spectrum(native,40e6),native_40msps_reference=spectrum(ref_native,40e6),
            same_coordinates_ours=spectrum(ours_roi),same_coordinates_reference=spectrum(composite),
            calibrated_reference_scale_ratio=(850000/70)/record['hz_ire'],
            aligned_rms_difference_ire=float(np.sqrt(np.mean((ours_roi-composite)**2)))))
        np.savez_compressed(folder/(record['file'].replace('.npz',f'-{branch}-aligned.npz')),ours=ours_roi,reference=composite)
    result=dict(records=reports,scope='Reference actual post-FM/deemphasis versus ours, common nominal Hz/IRE scaling; same source coordinates and resampler, fitted constant delay. Different transfer-function phase prevents exact waveform identity. Native spectra use linear fractional interpolation. No reference TBC or RGB involved.')
    result['sha256']={str(p):hashlib.sha256(p.read_bytes()).hexdigest() for p in [Path(__file__),folder/'fields.json',folder/'invocation.json']+[folder/r['file'] for r in candidates]}
    Path('docs/reference-stage-capture.json').write_text(json.dumps(result,indent=2)+'\n')
    print(json.dumps(result,indent=2))


if __name__=='__main__':run()
