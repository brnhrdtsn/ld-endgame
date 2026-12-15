"""Offline descriptor policy; no production RTL or streaming timing claim."""
from dataclasses import dataclass

MIN_POWER = 107374182400

def wrap(value):
    return (value + 32768) % 65536 - 32768

@dataclass(frozen=True)
class Burst:
    line: int
    good: bool
    supported: bool
    gap: bool
    phase: int
    power: int
    epoch: int = 0

    @property
    def measured(self):
        return self.good and self.supported and self.power >= MIN_POWER

def adjacent(a, b):
    return a.epoch == b.epoch and not b.gap and 2422 <= b.line-a.line <= 2662

def baseline(rows):
    output = []
    last = None
    stable = 0
    for b in rows:
        connected = last is not None and adjacent(last, b)
        predicted = wrap(last.phase + 32768) if last else 0
        error = wrap(b.phase-predicted)
        estimated = bool(not b.good and b.supported and b.power >= MIN_POWER
                         and connected and stable == 2 and abs(error) <= 4096)
        output.append(dict(good=bool(b.measured or estimated), estimated=estimated,
                           phase=predicted if estimated else b.phase,
                           reason='holdover' if estimated else 'measured' if b.measured else 'rejected'))
        stable = (2 if connected and abs(error) <= 512 and stable else 1) if b.measured else 0
        last = b
    return output

def recover(rows):
    """Preserve baseline; add only <=2 raw-bad lines bracketed by agreeing measurements.

    Use the left measured phase plus NTSC half-turns, not rejected measurements.
    Confirmation tolerance is512 Q16-turn codes. No interpolation/division needed.
    EOF, long runs, missing support, discontinuities and inconsistent endpoints add nothing.
    A future streaming implementation needs at most two future line descriptors.
    """
    output = baseline(rows)
    i = 0
    while i < len(rows):
        if rows[i].measured:
            i += 1
            continue
        first = i
        while i < len(rows) and not rows[i].measured:
            i += 1
        count = i-first
        if first == 0 or i == len(rows) or count > 2:
            continue
        span = rows[first-1:i+1]
        if not all(adjacent(a,b) for a,b in zip(span,span[1:])):
            continue
        if any(b.good or not b.supported for b in rows[first:i]):
            continue
        left = rows[first-1]
        predicted_right = wrap(left.phase + (count+1)*32768)
        if abs(wrap(rows[i].phase-predicted_right)) > 512:
            continue
        for j in range(first,i):
            if not output[j]['good']:
                output[j] = dict(good=True, estimated=True,
                                 phase=wrap(left.phase+(j-first+1)*32768), reason='bracket')
    return output
