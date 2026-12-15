"""Integer oracle and deterministic cycle vectors for isolated deemphasis RTL."""
import argparse
import hashlib
import json
from pathlib import Path
import numpy as np
from decoder.video_deemphasis import coefficients, apply
from decoder.composite_stimulus import generate
from decoder.video_fm import demodulate

SCALE = 4096
COEFF_SCALE = 131072
MINIMUM, MAXIMUM = -(1 << 23), (1 << 23) - 1


def parameters(system):
    b, a = coefficients(system)
    b0 = int(np.rint(b[0] * COEFF_SCALE))
    c = int(np.rint(-a[1] * COEFF_SCALE))
    b1 = COEFF_SCALE - b0 - c  # preserve unity DC gain exactly
    settle = int(np.ceil(np.log(1e-6) / np.log(abs(a[1]))))
    return b0, b1, c, settle


def rounded_saturated(accumulator):
    value = (int(accumulator) + COEFF_SCALE // 2) // COEFF_SCALE
    return min(MAXIMUM, max(MINIMUM, value)), not MINIMUM <= value <= MAXIMUM


class Filter:
    def __init__(self, system):
        self.b0, self.b1, self.c, self.settle = parameters(system)
        self.reset()

    def reset(self):
        self.x = self.y = 0
        self.remaining = self.settle

    def step(self, value, good=True):
        if not MINIMUM <= value <= MAXIMUM:
            raise ValueError('sample outside signed 24-bit range')
        if not good:
            self.reset()
            return 0, False, False
        y, clipped = rounded_saturated(self.b0 * value + self.b1 * self.x + self.c * self.y)
        self.x, self.y = value, y
        valid = self.remaining == 0 and not clipped
        self.remaining = max(0, self.remaining - 1)
        return y, valid, clipped


def run(destination):
    destination.mkdir(parents=True, exist_ok=True)
    report = {'sample_fraction_bits': 12, 'coefficient_fraction_bits': 17,
              'sample_rate_hz': 40000000, 'cases': [], 'formats': {}}
    rng = np.random.default_rng(20261014)
    for system in ('NTSC', 'PAL'):
        model = Filter(system)
        rows = []
        index = (1 << 32) - 100  # exercise index carry beyond 32 bits
        def emit(value=0, good=True, reset=False, idle=0):
            nonlocal index
            if reset:
                model.reset()
            expected, valid, clipped = model.step(int(value), good)
            rows.append(f'{int(reset)} {idle} {int(good)} {int(value)} {index:016x} {expected} {int(valid)} {int(clipped)}\n')
            index += 1
        # Reset, impulse, zero-input tail, DC steps, rails and random full range.
        signals = [np.r_[SCALE * 100, np.zeros(1200, dtype=int)],
                   np.repeat(np.array([-40, 0, 100, -500, 500]) * SCALE, 600),
                   np.repeat([MINIMUM, MAXIMUM, 0], 1500),
                   rng.integers(MINIMUM, MAXIMUM + 1, 5000)]
        n = np.arange(12000)
        for frequency in (100000, 1000000, 3000000, 4433618.75):
            signals.append(np.floor((30 + 100 * np.sin(2 * np.pi * frequency * n / 40e6)) * SCALE + .5).astype(np.int64))
        for values in signals:
            for i, value in enumerate(values):
                emit(value, reset=i == 0, idle=3 if i % 101 == 5 else 0)
        # Explicit gaps, short valid runs, repeated invalid tokens and restart.
        for i in range(1500):
            emit(100 * SCALE, good=not (400 <= i < 410 or i == 900), reset=i == 0)
        for i in range(500):
            emit(-40 * SCALE, good=i % 50 < 25, reset=i == 0)
        for noise in (0., .015):
            fixture = generate(system, noise_rms=noise)
            fm = demodulate(fixture['rf'], system=system, cutoff_hz=5200000)
            floating, reference_valid = apply(fm.ire, valid=fm.valid, system=system)
            values = np.floor(np.nan_to_num(fm.ire) * SCALE + .5).astype(np.int64)
            if np.any((values < MINIMUM) | (values > MAXIMUM)):
                raise AssertionError('fixture exceeds input headroom')
            results = []
            for i, (value, good) in enumerate(zip(values, fm.valid)):
                emit(value, good=bool(good), reset=i == 0)
                results.append(model.y / SCALE)
            # The oracle returns output validity before decrementing settling.
            integer_good = np.array([bool(int(row.split()[-2])) for row in rows[-len(values):]])
            np.testing.assert_array_equal(integer_good, reference_valid)
            error = np.array(results)[reference_valid] - floating[reference_valid]
            item = {'system': system, 'noise_rms': noise,
                    'max_error_ire': float(np.max(abs(error))),
                    'rms_error_ire': float(np.sqrt(np.mean(error**2))),
                    'max_input_abs_ire': float(np.max(abs(values)) / SCALE)}
            if item['max_error_ire'] >= .01:
                raise AssertionError(item)
            report['cases'].append(item)
        path = destination / (system + '.txt')
        path.write_bytes(''.join(rows).encode('ascii'))
        report['formats'][system] = dict(coefficients=list(parameters(system)),
                                         vectors=len(rows), sha256=hashlib.sha256(path.read_bytes()).hexdigest())
    (destination / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=Path('tmp/deemphasis-vectors'))
    run(parser.parse_args().output)
