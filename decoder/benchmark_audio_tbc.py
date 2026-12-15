"""Exercise audio mapping with previously audited real-RF RTL sync traces."""
import hashlib
import json
from pathlib import Path
import numpy as np
from decoder.analog_audio import decode_block
from decoder.audio_tbc import Anchor, FieldStart, resample, LINE_TICKS
from decoder.rf_conditioning import read_lds


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def main():
    audit = json.loads(Path('docs/sync-edge-survey.json').read_text())
    cases = []
    for case in audit['cases']:
        trace = Path(case['directory'])/'survey.txt'
        if sha(trace) != case['trace_sha256']:
            raise ValueError('RTL trace differs from existing audit')
        codes = read_lds(case['source'], case['start'], case['samples'])
        if hashlib.sha256(codes.astype('<u2').tobytes()).hexdigest() != case['codes_sha256']:
            raise ValueError('RF excerpt differs from existing audit')
        pcm, valid, _ = decode_block(codes)
        anchors, tick, previous = [], 0, None
        qualified_fields = []
        for line in trace.read_text().splitlines():
            fields = line.split()
            if fields[0] == 'FIELD':
                index, parity, known = map(int, fields[1:])
                qualified_fields.append(FieldStart(index, parity, good=bool(known)))
            if fields[0] != 'EDGE':
                continue
            _, _, _, index, phase, good, locked = map(int, fields[1:])
            if not (good and locked):
                continue
            current = index+phase/256
            if previous is not None:
                # Relative line ordinals only: not an HDMI presentation clock.
                lines = round((current-previous)/(40000000*1001/15750000))
                if lines < 1:
                    raise ValueError('unexpected duplicate or non-H edge')
                tick += lines*LINE_TICKS
            anchors.append(Anchor(tick, index, phase))
            previous = current
        frames = int(anchors[-1].tick*48000//27000000)
        result = resample(pcm, valid, source_first_rf=case['start']+50,
                          anchors=anchors, first_frame=0, frames=frames)
        bridged = resample(pcm, valid, source_first_rf=case['start']+50,
                          anchors=anchors, first_frame=0, frames=frames,
                          fields=qualified_fields)
        np.testing.assert_array_equal(bridged.pcm[result.valid], result.pcm[result.valid])
        recovered = (bridged.valid & ~result.valid).sum(axis=0)
        if np.min(recovered) < 30:
            raise AssertionError('expected supported vertical gap recovery')
        result = bridged
        if not np.all(np.isfinite(result.pcm)) or not np.all(result.pcm[~result.valid] == 0):
            raise AssertionError('invalid PCM was not muted')
        if np.min(result.valid.sum(axis=0)) < 800:
            raise AssertionError('insufficient real audio mapping coverage')
        dest = Path('tmp/audio-tbc')
        dest.mkdir(exist_ok=True)
        np.savez_compressed(dest/(case['name']+'.npz'), pcm=result.pcm,
                            valid=result.valid, position=result.source_pcm_position,
                            estimated_timing=result.estimated_timing)
        cases.append(dict(name=case['name'], start=case['start'],
                          rf_samples=case['samples'], anchors=len(anchors),
                          output_frames=frames,
                          valid_frames=result.valid.sum(axis=0).tolist(),
                          recovered_vbi_frames=recovered.tolist(),
                          estimated_timing_frames=int(result.estimated_timing.sum()),
                          muted_frames=(~result.valid).sum(axis=0).tolist(),
                          trace_sha256=sha(trace),
                          codes_sha256=case['codes_sha256']))
    report = dict(status='PASS', scope='Previously audited actual RTL edges plus offline analog audio and relative media line timeline. Not HDMI A/V sync or a listening-quality comparison.',
                  cases=cases, source_sha256={p: sha(p) for p in [
                      'decoder/audio_tbc.py', 'decoder/analog_audio.py',
                      'decoder/benchmark_audio_tbc.py', 'decoder/test_audio_tbc.py',
                      'decoder/audio_presentation.py', 'decoder/test_audio_presentation.py']})
    Path('docs/audio-tbc-vertical.json').write_text(json.dumps(report, indent=2)+'\n')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
