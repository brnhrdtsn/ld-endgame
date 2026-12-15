"""Measure controlled horizontal-line RF fixtures; not a complete disc model."""
import argparse
import hashlib
import json
import platform
from pathlib import Path
import numpy as np
import scipy
from decoder.composite_stimulus import generate, FORMATS
from decoder.video_fm import demodulate
from decoder.video_deemphasis import apply, TIME_CONSTANTS


def measure(fixture, recovered, valid, system, sample_rate=40e6):
    fmt = FORMATS[system]
    local = fixture['local_seconds']
    truth = fixture['truth_ire']
    levels = {}
    for level in (0, 20, 40, 60, 80, 100):
        mask = valid & fixture['active'] & (abs(truth - level) < .001)
        levels[str(level)] = float(np.mean(recovered[mask]) - level)
    sync = valid & (local > 1e-6) & (local < 3.7e-6)
    blanking = valid & (local > fmt.active_stop + .3e-6) & (local < fmt.line_seconds - .3e-6)
    # Threshold crossings from recovered samples, interpolated in interval-index
    # coordinates. Compare against identically shaped truth, without fitted shift.
    def crossings(values, mask, falling):
        v = values - fmt.sync_ire / 2
        change = ((v[:-1] >= 0) & (v[1:] < 0)) if falling else ((v[:-1] < 0) & (v[1:] >= 0))
        window = ((local < .5e-6) | (local > fmt.line_seconds - .5e-6)) if falling else (abs(local - 4.7e-6) < .5e-6)
        indices = np.flatnonzero(change & mask[:-1] & mask[1:] & window[:-1])
        return indices - v[indices] / (v[indices + 1] - v[indices])
    timing = {}
    for falling, label in ((True, 'fall'), (False, 'rise')):
        expected = crossings(truth, valid, falling)
        actual = crossings(recovered, valid, falling)
        if len(expected) != len(actual) or not len(actual):
            raise ValueError('missing or extra recovered sync edges')
        timing[label + '_edge_max_error_ns'] = float(np.max(abs(actual - expected)) / sample_rate * 1e9)
        timing[label + '_edge_count'] = len(actual)
    gains, phases = [], []
    for line in np.unique(fixture['line']):
        mask = valid & (fixture['line'] == line) & (local > fmt.burst_start + .5e-6) & (local < fmt.burst_stop - .5e-6)
        if mask.sum() < 30:
            continue
        angle = 2 * np.pi * fmt.fsc_hz * fixture['time_seconds'][mask]
        design = np.column_stack((np.sin(angle), np.cos(angle), np.ones(mask.sum())))
        ref = np.linalg.lstsq(design, truth[mask], rcond=None)[0]
        out = np.linalg.lstsq(design, recovered[mask], rcond=None)[0]
        ratio = complex(out[0], out[1]) / complex(ref[0], ref[1])
        gains.append(20 * np.log10(abs(ratio)))
        phases.append(np.degrees(np.angle(ratio)))
    if not gains:
        raise ValueError('no complete burst windows')
    return dict(valid_fraction=float(valid.mean()), grayscale_bias_ire=levels,
                sync_bias_ire=float(np.mean(recovered[sync]) - fmt.sync_ire),
                blanking_bias_ire=float(np.mean(recovered[blanking])),
                rms_error_ire=float(np.sqrt(np.mean((recovered[valid] - truth[valid])**2))),
                burst_gain_db_mean=float(np.mean(gains)),
                burst_gain_db_max_abs=float(np.max(abs(np.array(gains)))),
                burst_phase_degrees_max_abs=float(np.max(abs(np.array(phases)))),
                burst_lines=len(gains), **timing)


def run(destination):
    destination.mkdir(parents=True, exist_ok=True)
    report = dict(kind='synthetic horizontal-line FM and deemphasis reference',
                  python=platform.python_version(), numpy=np.__version__, scipy=scipy.__version__,
                  sample_rate_hz=40000000, lines=32, input_bits=10, seed=1,
                  fm_cutoff_hz=5200000, fixture_cutoff_hz=5200000, fir_taps=129,
                  kaiser_beta=8, edge_guard=2048, envelope_floor=.15, rf_amplitude=.8,
                  deemphasis_time_constants_seconds=TIME_CONSTANTS,
                  hardware_tested=False, real_recording_tested=False, cases=[])
    for system in FORMATS:
        for noise in (0., .015):
            fixture = generate(system, noise_rms=noise)
            fm = demodulate(fixture['rf'], system=system, cutoff_hz=5200000)
            recovered, valid = apply(fm.ire, valid=fm.valid, system=system)
            name = f'{system}-{noise}'
            item = dict(name=name, system=system, noise_rms=noise,
                        **measure(fixture, recovered, valid, system))
            for key, dtype in (('rf', '<u2'), ('truth_ire', '<f8')):
                item[key + '_sha256'] = hashlib.sha256(fixture[key].astype(dtype).tobytes()).hexdigest()
            np.savez_compressed(destination / (name + '.npz'), **fixture,
                                recovered_ire=recovered, valid=valid, sample_index=fm.sample_index)
            report['cases'].append(item)
    (destination / 'report.json').write_text(json.dumps(report, indent=2, allow_nan=False) + '\n')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=Path('tmp/composite-reference'))
    run(parser.parse_args().output)
