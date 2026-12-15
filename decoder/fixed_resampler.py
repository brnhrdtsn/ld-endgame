"""Quantized NTSC interpolation coefficients and independent integer oracle."""
import hashlib
import json
import platform
from pathlib import Path
import numpy as np
from decoder.ntsc_tbc import interpolate, FS, CUTOFF_HZ

PHASES = 256
SCALE = 1 << 17


def coefficients():
    distance = np.arange(-47, 49)[None, :] - np.arange(PHASES)[:, None]/PHASES
    weights = (2*CUTOFF_HZ/FS)*np.sinc((2*CUTOFF_HZ/FS)*distance)*np.kaiser(96, 8)
    weights /= weights.sum(axis=1)[:, None]
    result = np.rint(weights*SCALE).astype(np.int64)
    result[:,47] += SCALE-result.sum(axis=1)
    assert np.all(abs(result) < 1 << 17)
    return result


def evaluate(samples, phase):
    samples = np.asarray(samples)
    if (samples.shape != (96,) or not np.issubdtype(samples.dtype,np.integer)
            or np.any(samples < -(1<<23)) or np.any(samples >= 1<<23)):
        raise ValueError('expected 96 signed 24-bit samples')
    samples=samples.astype(np.int64)
    if not isinstance(phase,(int,np.integer)) or not 0 <= phase < PHASES:
        raise ValueError('phase out of range')
    accumulator = int(samples @ coefficients()[phase])
    rounded = (accumulator + SCALE//2)//SCALE
    clipped = not -(1<<23) <= rounded < 1<<23
    return max(-(1<<23), min((1<<23)-1, rounded)), clipped


def run():
    root = Path('tmp/resampler-vectors')
    root.mkdir(parents=True, exist_ok=True)
    table = coefficients()
    # Wide ROM word: lane zero is the least-significant signed 18-bit value.
    rom = ''.join(''.join(f'{int(c)&0x3ffff:018b}' for c in group[::-1])+'\n'
                  for phase in table for group in phase.reshape(3,32))
    # Explicit power-of-two storage avoids uninitialized vendor ROM padding.
    rom += ('0'*576+'\n')*256
    (root/'coefficients.bin').write_text(rom)
    rng = np.random.default_rng(20261014)
    signals = [np.full(96, v, np.int64) for v in (-8388608, -163840, 0, 409600, 8388607)]
    signals += [rng.integers(-(1<<23), 1<<23, 96) for _ in range(512)]
    signals += [np.where(table[p] >= 0, 8388607, -8388608) for p in (0,64,128,255)]
    signals += [np.where(table[p] >= 0, -8388608, 8388607) for p in (0,64,128,255)]
    rows=[]
    for i, samples in enumerate(signals):
        phase = i%256
        expected, clip = evaluate(samples, phase)
        rows.append(f'{phase} {expected} {int(clip)} '+ ' '.join(map(str,samples))+'\n')
    (root/'vectors.txt').write_text(''.join(rows))
    measures=[]
    n=np.arange(5000)
    positions=np.arange(100,4900,2.7931)+.12345
    # Nearest phase, including carry to the next integer support window.
    quantized=np.floor(positions*PHASES+.5).astype(np.int64)
    floor=quantized//PHASES
    phases=quantized%PHASES
    for frequency in (0, .1e6, 1e6, 3e6,315e6/88,4.2e6,6.8e6,7.2e6,9e6,12e6):
        values=np.full(len(n),20.) if frequency == 0 else 20*np.sin(2*np.pi*frequency*n/FS+.37)
        integer=np.rint(values*4096).astype(np.int64)
        windows=integer[floor[:,None]+np.arange(-47,49)]
        fixed=((np.sum(windows*table[phases],axis=1)+SCALE//2)//SCALE)/4096
        reference,_=interpolate(values,np.ones(len(n),bool),positions)
        peak=float(np.max(abs(fixed-reference)))
        if peak >= .03: raise AssertionError('fixed-point interpolation error budget')
        if frequency >= 6.8e6 and np.max(abs(fixed)) >= .003:
            raise AssertionError('alias rejection regression')
        measures.append(dict(frequency_hz=frequency, max_error_ire=peak,
                             rms_error_ire=float(np.sqrt(np.mean((fixed-reference)**2))),
                             output_peak_ire=float(np.max(abs(fixed)))))
    report=dict(python=platform.python_version(),numpy=np.__version__,
                phases=PHASES,taps=96,lanes=32,sample_fraction_bits=12,
                coefficient_fraction_bits=17,coefficient_rom_bits=256*96*18,
                coefficient_rom_allocated_bits=1024*576,
                coefficient_sha256=hashlib.sha256(rom.encode()).hexdigest(),
                vectors=len(rows),measurements=measures,hardware_tested=False)
    from decoder.ntsc_fields import generate
    from decoder.ntsc_sync import recover
    from decoder.ntsc_tbc import correct
    from decoder.video_fm import demodulate
    from decoder.video_deemphasis import apply
    fixture=generate(fields=1,full_band_burst=True,jitter_us=.65,rate_ppm=700,noise_rms=.015)
    fm=demodulate(fixture['rf'],system='NTSC',cutoff_hz=5200000)
    values,good=apply(fm.ire,valid=fm.valid,system='NTSC')
    out=correct(values,good,recover(values,good))
    positions=out.source_position[out.row_good][::8,::7].ravel()
    quantized=np.floor(positions*PHASES+.5).astype(np.int64)
    indices=quantized[:,None]//PHASES + np.arange(-47,49)
    supported=np.all(good[indices],axis=1)
    windows=np.rint(values[indices[supported]]*4096).astype(np.int64)
    actual=((np.sum(windows*table[quantized[supported]%PHASES],axis=1)+SCALE//2)//SCALE)/4096
    reference,mask=interpolate(values,good,positions[supported])
    error=actual[mask]-reference[mask]
    report['composite']=dict(pixels=int(mask.sum()),max_error_ire=float(np.max(abs(error))),
                             rms_error_ire=float(np.sqrt(np.mean(error**2))))
    if report['composite']['max_error_ire'] >= .08: raise AssertionError('composite error budget')
    (root/'report.json').write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps(report,indent=2))


if __name__ == '__main__': run()
