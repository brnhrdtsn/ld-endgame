"""Generate full-field NTSC RF, quality results and sample-level RTL vectors."""
import argparse
import hashlib
import json
import platform
from pathlib import Path
import numpy as np
import scipy
from decoder.ntsc_fields import generate
from decoder.ntsc_sync import recover
from decoder.video_fm import demodulate
from decoder.video_deemphasis import apply


def run(destination):
    destination.mkdir(parents=True, exist_ok=True)
    report = dict(sample_rate_hz=40000000, input_fraction_bits=12,
                  python=platform.python_version(), numpy=np.__version__, scipy=scipy.__version__,
                  seed=1, rf_amplitude=.8, fm_cutoff_hz=5200000, fm_taps=129,
                  fm_edge_guard=2048, envelope_floor=.15, edge_sigma_samples=3.,
                  fall_threshold_ire=-25, rise_threshold_ire=-15,
                  hardware_tested=False, real_recording_tested=False, cases=[])
    for name, settings, wanted in (
        ('clean', {}, [0, 1, 2]),
        ('disturbed', dict(jitter_us=.65, rate_ppm=700, noise_rms=.015,
                           missing_h=(60, 61), missing_vertical=((1, 8),)), [0, 2])):
        f = generate(**settings)
        fm = demodulate(f['rf'], system='NTSC', cutoff_hz=5200000)
        y, good = apply(fm.ire, valid=fm.valid, system='NTSC')
        values = np.floor(np.nan_to_num(y) * 4096 + .5).astype(np.int64)
        if np.any((values < -(1 << 23)) | (values >= (1 << 23))):
            raise AssertionError('sync input exceeds signed 24-bit range')
        # Invalid interval after line acquisition: neither a pulse nor lock may
        # bridge it. The following ordinary lines must reacquire before field 2.
        if name == 'disturbed':
            good[300000:300500] = False
        result = recover(values / 4096, good)
        if len(result['fields']) != len(wanted):
            raise AssertionError('unexpected field count')
        for event, number in zip(result['fields'], wanted):
            if not event['parity_known'] or event['parity'] != number % 2:
                raise AssertionError('incorrect field parity')
        expected_h = np.array([p[1] for p in f['pulses'] if p[0] == 1 and not p[3]])
        errors = [float(np.min(abs(expected_h - p['start']))) for p in result['lines']]
        if max(errors) >= 4:
            raise AssertionError('sync edge error exceeds 100 ns')
        # Mask bit plus signed 24-bit sample. Index is supplied independently by TB.
        packed = (values & 0xffffff) | (good.astype(np.int64) << 24)
        sample_file = destination / (name + '.hex')
        with sample_file.open('w', encoding='ascii', newline='\n') as stream:
            np.savetxt(stream, packed, fmt='%07x')
        fields = {p['confirmed_at']: p for p in result['fields']}
        lines = {p['start']: p for p in result['lines']}
        rows = []
        for p in result['pulses']:
            field = fields.get(p.end)
            line = lines.get(p.start, {})
            rows.append(f'{p.end} {p.kind} {p.start} {int(field is not None)} '
                        f'{field["start"] if field else 0} {field["parity"] if field else 0} '
                        f'{int(field["parity_known"]) if field else 0} '
                        f'{int(line.get("locked", False))} {line.get("missed", 0)}\n')
        (destination / (name + '.events')).write_bytes(''.join(rows).encode('ascii'))
        np.savez_compressed(destination / (name + '.npz'), rf=f['rf'], truth_ire=f['truth_ire'],
                            recovered_ire=y, valid=good, field_starts=f['field_starts'])
        report['cases'].append(dict(name=name, settings=f['settings'],
            invalid_interval=[300000, 300500] if name == 'disturbed' else None,
            samples=len(values), pulses=len(result['pulses']), fields=result['fields'],
            lines=len(result['lines']), missed_lines=sum(p['missed'] for p in result['lines']),
            max_line_edge_error_ns=max(errors)*25,
            max_field_edge_error_ns=max(abs(p['start'] - f['field_starts'][k]) for p, k in zip(result['fields'], wanted))*25,
            sample_file_sha256=hashlib.sha256(sample_file.read_bytes()).hexdigest(),
            rf_sha256=hashlib.sha256(f['rf'].astype('<u2').tobytes()).hexdigest()))
    (destination / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=Path('tmp/ntsc-sync-vectors'))
    run(parser.parse_args().output)
