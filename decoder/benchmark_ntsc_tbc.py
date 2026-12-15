"""Measure NTSC line TBC against fixture time-warp truth, never fed to TBC."""
import argparse
import hashlib
import json
import platform
from pathlib import Path
import numpy as np
import scipy
from decoder.ntsc_fields import generate
from decoder.ntsc_sync import recover
from decoder.ntsc_tbc import correct, interpolate, LINE_SAMPLES, TAPS, CUTOFF_HZ
from decoder.video_fm import demodulate
from decoder.video_deemphasis import apply
from decoder.ntsc_burst import align


def run(destination):
    destination.mkdir(parents=True, exist_ok=True)
    report = dict(python=platform.python_version(), numpy=np.__version__, scipy=scipy.__version__,
                  input_rate_hz=40000000, output_rate_hz=4*315e6/88, samples_per_line=910,
                  taps=TAPS, cutoff_hz=CUTOFF_HZ, kaiser_beta=8, seed=1,
                  hardware_tested=False, real_recording_tested=False, cases=[])
    for name, settings in (
        ('clean', {}),
        ('warped', dict(jitter_us=.65, rate_ppm=700, noise_rms=.015)),
        ('damaged', dict(jitter_us=.65, rate_ppm=700, noise_rms=.015,
                         missing_h=(60, 61), missing_vertical=((1, 8),)))):
        fixture = generate(full_band_burst=True, **settings)
        fm = demodulate(fixture['rf'], system='NTSC', cutoff_hz=5200000)
        values, valid = apply(fm.ire, valid=fm.valid, system='NTSC')
        if name == 'damaged': valid[300000:300500] = False
        sync = recover(values, valid)
        out = correct(values, valid, sync)
        aligned = align(values, valid, out)
        relative_before, relative_after = [], []
        segment_before, segment_after = [], []
        def centered(phases):
            phases = np.asarray(phases)
            if not len(phases): return []
            center = np.angle(np.mean(np.exp(1j*phases)))
            return np.degrees(np.angle(np.exp(1j*(phases-center)))).tolist()
        corrected_errors, fixed_grid_errors, pixel_errors, burst_phases = [], [], [], []
        for f, event in enumerate(out.fields):
            before, after = [], []
            run_before, run_after, previous_row = [], [], -2
            actual_field = int(np.argmin(abs(fixture['field_starts'] - event['start'])))
            rows = np.flatnonzero(out.row_good[f])
            for row in rows:
                relative = .5*event['parity'] + row + np.arange(910)/910
                target = (16 + 262.5*actual_field + relative) * LINE_SAMPLES
                oracle = np.interp(target, fixture['warp_nominal'], fixture['warp_actual'])
                corrected_errors.extend((out.source_position[f, row] - oracle)*25)
                fixed_grid = event['refined_start'] + relative*LINE_SAMPLES
                fixed_grid_errors.extend((fixed_grid - oracle)*25)
                # Same signal/kernel at the independently known warp coordinates
                # isolates sync/timing error from interpolator spectral error.
                truth_pixels, good = interpolate(values, valid, oracle)
                pixel_errors.extend(out.ire[f, row][good] - truth_pixels[good])
                local = np.arange(910) * (1001 / 15_750_000) / 910
                burst = good & (local > 5.8e-6) & (local < 7.3e-6)
                angle = 2*np.pi*(315e6/88)*local[burst]
                design = np.column_stack((np.sin(angle), np.cos(angle), np.ones(burst.sum())))
                reference = np.linalg.lstsq(design, truth_pixels[burst], rcond=None)[0]
                measured = np.linalg.lstsq(design, out.ire[f, row][burst], rcond=None)[0]
                if np.hypot(reference[0], reference[1]) > 10:
                    ratio = complex(measured[0], measured[1]) / complex(reference[0], reference[1])
                    burst_phases.append(float(np.degrees(np.angle(ratio))))
                    if aligned.status[f, row] == 'measured':
                        if row != previous_row + 1:
                            segment_before.extend(centered(run_before))
                            segment_after.extend(centered(run_after))
                            run_before, run_after = [], []
                        fit = np.linalg.lstsq(design, aligned.ire[f, row][burst], rcond=None)[0]
                        before.append(np.angle(ratio))
                        after.append(np.angle(complex(fit[0], fit[1]) / complex(reference[0], reference[1])))
                        run_before.append(before[-1])
                        run_after.append(after[-1])
                        previous_row = row
            segment_before.extend(centered(run_before))
            segment_after.extend(centered(run_after))
            # Acquisition fixes an arbitrary field phase: measure dispersion,
            # not absolute hue/timing accuracy, over the same measured rows.
            for phases, destination_errors in ((before, relative_before), (after, relative_after)):
                phases = np.asarray(phases)
                if len(phases):
                    center = np.angle(np.mean(np.exp(1j*phases)))
                    destination_errors.extend(np.degrees(np.angle(np.exp(1j*(phases-center)))))
        corrected_errors, fixed_grid_errors, pixel_errors = map(np.asarray,
            (corrected_errors, fixed_grid_errors, pixel_errors))
        if not len(corrected_errors) or np.max(abs(corrected_errors)) >= 40:
            raise AssertionError('TBC timing regression')
        if name == 'damaged' and (out.valid[0, 43:46].any() or len(out.fields) != 2):
            raise AssertionError('TBC concealed missing sync')
        reasons, counts = np.unique(out.reason, return_counts=True)
        if len(burst_phases) < 400:
            raise AssertionError('insufficient full-amplitude burst windows')
        item = dict(name=name, settings=fixture['settings'], fields=out.fields,
                    relative_burst_before_rms_degrees=float(np.sqrt(np.mean(np.square(relative_before)))),
                    relative_burst_after_rms_degrees=float(np.sqrt(np.mean(np.square(relative_after)))),
                    lock_segment_before_rms_degrees=float(np.sqrt(np.mean(np.square(segment_before)))),
                    lock_segment_after_rms_degrees=float(np.sqrt(np.mean(np.square(segment_after)))),
                    burst_status_counts=dict(zip(*[a.tolist() for a in np.unique(aligned.status, return_counts=True)])),
                    row_counts=dict(zip(reasons.tolist(), counts.tolist())),
                    valid_pixels=int(out.valid.sum()),
                    uncorrected_timing_rms_ns=float(np.sqrt(np.mean(fixed_grid_errors**2))),
                    uncorrected_timing_max_ns=float(np.max(abs(fixed_grid_errors))),
                    corrected_timing_rms_ns=float(np.sqrt(np.mean(corrected_errors**2))),
                    corrected_timing_max_ns=float(np.max(abs(corrected_errors))),
                    timing_induced_pixel_rms_ire=float(np.sqrt(np.mean(pixel_errors**2))),
                    burst_phase_error_rms_degrees=float(np.sqrt(np.mean(np.array(burst_phases)**2))),
                    burst_phase_error_max_degrees=float(np.max(abs(np.array(burst_phases)))),
                    measured_burst_lines=len(burst_phases),
                    invalid_interval=[300000, 300500] if name == 'damaged' else None,
                    rf_sha256=hashlib.sha256(fixture['rf'].astype('<u2').tobytes()).hexdigest())
        report['cases'].append(item)
        if (len(segment_after) < 400 or item['lock_segment_after_rms_degrees'] >= 3
                or item['lock_segment_after_rms_degrees'] >= item['lock_segment_before_rms_degrees']/3):
            raise AssertionError(f'burst relative alignment regression: {name}, {len(segment_after)} lines, {item["lock_segment_after_rms_degrees"]:.6f} degrees within lock segments')
        np.savez_compressed(destination / (name + '-burst.npz'), ire=aligned.ire, valid=aligned.valid,
                            source_position=aligned.source_position, status=aligned.status,
                            phase_adjustment=aligned.phase_adjustment, amplitude=aligned.amplitude)
        np.savez_compressed(destination / (name + '.npz'), ire=out.ire, valid=out.valid,
                            source_position=out.source_position, row_good=out.row_good,
                            reason=out.reason, line_start=out.line_start, line_end=out.line_end)
    (destination / 'report.json').write_text(json.dumps(report, indent=2, allow_nan=False) + '\n')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=Path('tmp/ntsc-tbc-reference'))
    run(parser.parse_args().output)
