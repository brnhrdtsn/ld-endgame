"""Measure real-field sync phase and image registration; not a motion-quality oracle."""
import hashlib
import json
import re
import shutil
import subprocess
from pathlib import Path

import numpy as np
from scipy.ndimage import gaussian_filter, shift

from decoder.video_deemphasis import apply
from decoder.ntsc_sync import recover
from decoder.ntsc_metadata import Metadata

DEST = Path('tmp/ntsc-rf-fields')


def phase_check():
    source = json.loads((DEST/'source.json').read_text())
    fm = np.loadtxt(DEST/'capture.fm', dtype=np.int64, converters=lambda x: int(x, 16))
    values = fm & 0xffffff
    values = np.where(values & 0x800000, values-0x1000000, values)
    values, valid = apply(values/4096, valid=(fm >> 24).astype(bool), system='NTSC')
    sync = recover(values, valid, start_sample=source['start_sample'])
    meta = Metadata()
    events = [(f['start'], 0, f) for f in sync['fields']]
    events += [(line['start'], 1, line) for line in sync['lines']]
    rows = {f['start']: [] for f in sync['fields']}
    for index, kind, event in sorted(events, key=lambda item: (item[0], item[1])):
        if kind == 0:
            meta.field(index, event['parity'], event['parity_known'])
        else:
            d = meta.line(index)
            if d.known and 21 <= d.slot < 261:
                rows[d.field].append(d)
    fields = []
    for f in sync['fields']:
        crop = rows[f['start']]
        if len(crop) != 240:
            continue  # A following boundary can be present without its picture.
        if [d.slot for d in crop] != list(range(21, 261)):
            raise AssertionError('Duplicate/missing crop rows')
        indices = np.array([d.line for d in crop])
        period = float(np.median(np.diff(indices)))
        phase = (indices-f['start'])/period-np.arange(21, 261)
        error = float(np.max(np.abs(phase-f['parity']/2)))
        # An integer median H period accumulates rounding error over 240 lines.
        # Fit the period instead and test the extrapolated phase and residuals.
        fitted_period, offset = np.polyfit(np.arange(21, 261), indices-f['start'], 1)
        fitted_phase = float(offset/fitted_period)
        residual = float(np.max(np.abs(indices-f['start']-
                         (np.arange(21, 261)*fitted_period+offset)))/fitted_period)
        if (not f['parity_known'] or not 2530 < fitted_period < 2555 or
                abs(fitted_phase-f['parity']/2) > .1 or residual > .1):
            raise AssertionError(f'Unqualified field phase: {f}, error={error}')
        fields.append(dict(field_timestamp=f['start'], parity=f['parity'], rows=240,
                           median_period_samples=period, median_phase_lines=float(np.median(phase)),
                           median_period_max_phase_error_lines=error,
                           fitted_period_samples=float(fitted_period), fitted_phase_lines=fitted_phase,
                           max_fit_residual_lines=residual))
    if len(fields) != 6:
        raise AssertionError(f'Expected six complete real fields, got {len(fields)}')
    if any(a['parity'] == b['parity'] for a, b in zip(fields, fields[1:])):
        raise AssertionError('Nonalternating reference fields')
    (DEST/'reference-phase.json').write_text(json.dumps(fields, indent=2)+'\n')
    print(json.dumps(fields, indent=2))
    return fields


def report():
    from PIL import Image
    fields = json.loads((DEST/'reference-phase.json').read_text())
    frames = np.loadtxt(DEST/'frames.txt', dtype=np.int64)
    if frames.shape != (6, 3) or not np.array_equal(frames[:, 1:],
            [[f['field_timestamp'], f['parity']] for f in fields]):
        raise AssertionError('Offline reference and RTL field time/parity differ')
    ingest = np.loadtxt(DEST/'ingest.txt', dtype=np.int64,
                        converters={3: lambda x: int(x, 16)})
    first = ingest[ingest[:, 0] == 0]
    previous = np.loadtxt('tmp/video-raster/real-field.hex', dtype=np.int64,
                          converters=lambda x: int(x, 16))
    if (first.shape != (752*240, 4) or frames[0, 1] != 40013830 or
            not np.array_equal(first[:, 3], previous[first[:, 1]*752+first[:, 2]])):
        raise AssertionError('First field differs from the prior RTL capture')
    crop_qualification = []
    for f in range(6):
        samples = ingest[ingest[:, 0] == f]
        bad_colour = ((samples[:, 3] >> 24) & 1) == 0
        retained = (samples[:, 2] >= 16) & (samples[:, 2] < 736)
        crop_qualification.append(dict(frame=f,
            colour_invalid_source_columns=np.unique(samples[bad_colour, 2]).tolist(),
            colour_invalid_pixels_inside_crop=int(np.count_nonzero(bad_colour & retained))))
    pictures = [np.asarray(Image.open(DEST/f'frame-{i:02d}.png'), dtype=float) for i in range(6)]
    # Low-pass luminance suppresses bob's inherent alternating-line sharpness.
    # Translation estimates may include actual camera/object motion; no quality gate.
    images = [gaussian_filter(p @ np.array([.299, .587, .114]), 1.2) for p in pictures]
    roi = np.s_[32:448:2, 48:672:2]
    measurements = []
    for a, b in zip(images, images[1:]):
        candidates = []
        for dy in np.arange(-2, 2.01, .25):
            for dx in np.arange(-2, 2.01, .5):
                moved = shift(b, (dy, dx), order=1, mode='nearest', prefilter=False)
                delta = a[roi]-moved[roi]
                candidates.append((float(np.mean(np.abs(delta))), float(dy), float(dx)))
        mae, dy, dx = min(candidates)
        measurements.append(dict(shift_applied_to_next_dy=dy, shift_applied_to_next_dx=dx,
                                 registered_mean_absolute_luma_error=mae,
                                 unregistered_mean_absolute_luma_error=float(np.mean(np.abs(a[roi]-b[roi])))))
    probe = shutil.which('ffprobe')
    if not probe:
        raise RuntimeError('ffprobe required to verify preview timing/aspect')
    media = {}
    for name, rate in [('preview.mp4', '60000/1001'), ('preview-slow.mp4', '6/1')]:
        info = json.loads(subprocess.check_output([probe, '-v', 'error', '-select_streams', 'v:0',
                          '-show_entries', 'stream=width,height,r_frame_rate,nb_frames,sample_aspect_ratio,display_aspect_ratio,duration',
                          '-of', 'json', str(DEST/name)], text=True))['streams'][0]
        if (info['width'], info['height'], info['nb_frames'], info['r_frame_rate'],
            info['sample_aspect_ratio'], info['display_aspect_ratio']) != (720,480,'6',rate,'8:9','4:3'):
            raise AssertionError(f'Unexpected preview encoding: {info}')
        media[name] = dict(**info, sha256=hashlib.sha256((DEST/name).read_bytes()).hexdigest())
    diagnostics = re.search(r'DIAGNOSTIC: rejected_lines=(\d+) aborted_metadata=(\d+) dropped_lines=(\d+) dropped_intervals=(\d+)',
                            (DEST/'simulation.log').read_text())
    if not diagnostics:
        raise AssertionError('Missing acquisition/blanking diagnostics')
    result = dict(fields=fields, adjacent_frame_registration=measurements, media=media,
                  crop_qualification=crop_qualification,
                  first_field_matches_prior_rtl_fixture_pixels=len(first),
                  acquisition_and_blanking_diagnostics=dict(zip(
                      ['rejected_lines','aborted_metadata','dropped_lines','dropped_intervals'],
                      map(int, diagnostics.groups()))),
                  interpretation='Diagnostic translation search only; scene motion, noise and bob sharpness changes prevent interpreting it as measured decoder jitter.',
                  reference='offline fixed FM vectors, deemphasis/sync/metadata versus RTL field identifiers',
                  source_sha256={str(p): hashlib.sha256(Path(p).read_bytes()).hexdigest() for p in [
                      'decoder/check_rtl_field_sequence.py','decoder/video_deemphasis.py',
                      'decoder/ntsc_sync.py','decoder/ntsc_metadata.py',
                      DEST/'capture.fm',DEST/'frames.txt',DEST/'raster.hex',
                      DEST/'ingest.txt','tmp/video-raster/real-field.hex']},
                  hardware_tested=False)
    Path('docs/ntsc-rf-field-quality.json').write_text(json.dumps(result, indent=2)+'\n')
    print(json.dumps(measurements, indent=2))


if __name__ == '__main__':
    import argparse
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('action', choices=['phase', 'report'])
    phase_check() if p.parse_args().action == 'phase' else report()
