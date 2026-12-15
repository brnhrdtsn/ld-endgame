"""Generate deterministic RF fixtures and quality measurements, not speed claims."""
import argparse
import hashlib
import json
import platform
from pathlib import Path
import numpy as np
import scipy
from decoder.video_fm import synthesize, demodulate


def run(destination):
    destination.mkdir(parents=True, exist_ok=True)
    settings = dict(sample_rate=40000000.0, cutoff_hz=4500000.0, taps=129,
                    edge_guard=2048, envelope_floor=0.15)
    report = {'kind': 'synthetic offline FM reference', 'sample_rate_hz': 40000000,
              'samples_per_case': 65536, 'input_bits': 10,
              'python': platform.python_version(), 'numpy': np.__version__, 'scipy': scipy.__version__,
              'hardware_tested': False, 'real_recording_tested': False,
              'deemphasis_applied': False, 'decoder_settings': settings,
              'stimulus': {'bias_ire': 30, 'tone_amplitude_ire': 20, 'rf_amplitude': 0.8,
                           'seed': 1, 'phase_initial_radians': 0.37}, 'cases': []}
    n = np.arange(65536)
    for system in ('NTSC', 'PAL'):
        for tone in (0, 100000, 500000, 1000000, 2000000, 3000000, 4000000):
            for noise in (0.0, 0.015):
                name = f'{system}-{tone}-{noise}'
                angle = 2 * np.pi * tone * n / 40000000
                levels = 30 + 20 * np.sin(angle)
                codes = synthesize(levels, system=system, noise_rms=noise)
                out = demodulate(codes, system=system, **settings)
                mask = out.valid
                error = out.ire[mask] - levels[:-1][mask]
                item = {'name': name, 'system': system, 'tone_hz': tone, 'rf_noise_rms': noise,
                        'valid_fraction': float(mask.mean()),
                        'bias_ire': float(error.mean()), 'rms_error_ire': float(np.sqrt(np.mean(error**2))),
                        'rf_sha256': hashlib.sha256(codes.astype('<u2').tobytes()).hexdigest(),
                        'truth_sha256': hashlib.sha256(levels[:-1].astype('<f8').tobytes()).hexdigest()}
                if tone:
                    design = np.column_stack((np.sin(angle[:-1][mask]), np.cos(angle[:-1][mask]), np.ones(mask.sum())))
                    fit = np.linalg.lstsq(design, out.ire[mask], rcond=None)[0]
                    item['gain_db'] = float(20 * np.log10(np.hypot(fit[0], fit[1]) / 20))
                    item['phase_degrees'] = float(np.degrees(np.arctan2(fit[1], fit[0])))
                np.savez_compressed(destination / (name + '.npz'), rf=codes, truth_ire=levels[:-1],
                                    recovered_ire=out.ire, valid=out.valid, sample_index=out.sample_index)
                report['cases'].append(item)
    (destination / 'report.json').write_text(json.dumps(report, indent=2, allow_nan=False) + '\n')
    print(f'Wrote {len(report["cases"])} fixtures and report to {destination}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=Path('tmp/video-fm-reference'))
    run(parser.parse_args().output)
