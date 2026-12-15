"""Causal NTSC pulse/field reference. Fixed 40 MSPS, calibrated composite IRE.

    No predicted sync events, resampling, adaptive clamp or field concealment.
"""
from dataclasses import dataclass
import numpy as np


@dataclass(frozen=True)
class Pulse:
    kind: int  # 1 horizontal, 2 equalizing, 3 broad vertical
    start: int
    end: int


class Tracker:
    """Event-domain field recognizer, directly implementable as a small FSM."""
    def __init__(self):
        self.reset()

    def reset(self):
        self.position = 0
        self.last_pulse = self.first_eq = 0
        self.last_h = None
        self.run = 0
        self.locked = False
        self.parity = 0
        self.parity_known = False

    def step(self, pulse):
        field = None
        missed = 0
        if pulse.kind == 1:
            if self.last_h is None:
                self.run = 1
            else:
                delta = pulse.start - self.last_h
                multiple = next((m for m in range(1, 5) if abs(delta - 2542 * m) <= 120 * m), 0)
                if multiple == 1:
                    self.run = min(3, self.run + 1)
                elif multiple and self.locked:
                    missed = multiple - 1
                else:
                    self.run = 1
                self.locked = self.run >= 3
            self.last_h = pulse.start
        # Field sequence: six E, six V, six E, all half-line spaced.
        expected = 2 if self.position < 6 or self.position >= 12 else 3
        spaced = 1211 <= pulse.start - self.last_pulse <= 1331
        if self.position and pulse.kind == expected and spaced:
            self.position += 1
            if self.position == 18:
                field = (self.first_eq, self.parity, self.parity_known)
                self.position = 0
        elif pulse.kind == 2:
            self.position = 1
            self.first_eq = pulse.start
            delta = pulse.start - self.last_h if self.last_h is not None else -1
            self.parity = int(1211 <= delta <= 1331)
            self.parity_known = self.locked and (self.parity == 1 or 2422 <= delta <= 2662)
        else:
            self.position = 0
        self.last_pulse = pulse.start
        return field, missed


def recover(values, valid=None, *, start_sample=0):
    """Threshold and qualify pulses, preserving integer RF interval indices.

    Falling threshold -25 IRE, rising -15 IRE; 25 ns sample precision. The
    threshold crossing is reported after the pulse ends and passes width checks.
    Invalid samples discard any crossing pulse and all acquisition state.
    """
    values = np.asarray(values, dtype=float)
    if values.ndim != 1 or not isinstance(start_sample, int) or start_sample < 0:
        raise ValueError('invalid stream or start index')
    if valid is None:
        valid = np.isfinite(values)
    valid = np.asarray(valid, dtype=bool)
    if valid.shape != values.shape or np.any(valid & ~np.isfinite(values)):
        raise ValueError('invalid sample validity')
    # Only threshold transitions/invalid-run boundaries require scalar work.
    state = np.zeros(len(values), dtype=np.int8)
    state[valid & (values <= -25)] = -1
    state[valid & (values >= -15)] = 1
    state[~valid] = 2
    decisive = np.flatnonzero(state)
    if len(decisive):
        decisive = decisive[np.r_[True, state[decisive[1:]] != state[decisive[:-1]]]]
    tracker = Tracker()
    pulses, fields, lines = [], [], []
    low_start = None
    armed = False  # avoid accepting the tail of a pulse at block/gap start
    for offset in decisive:
        index = int(offset) + start_sample
        level = state[offset]
        if level == 2:
            tracker.reset()
            low_start, armed = None, False
        elif level == -1:
            if armed:
                low_start = index
                armed = False
        else:
            armed = True
            if low_start is None:
                continue
            width = index - low_start
            kind = 2 if 60 <= width <= 120 else 1 if 140 <= width <= 240 else 3 if 960 <= width <= 1200 else 0
            if kind:
                pulse = Pulse(kind, low_start, index)
                pulses.append(pulse)
                field, missed = tracker.step(pulse)
                if field is not None:
                    fields.append(dict(start=field[0], parity=field[1], parity_known=field[2], confirmed_at=index))
                if kind == 1:
                    lines.append(dict(start=low_start, locked=tracker.locked, missed=missed))
            elif width >= 60:
                tracker.position = 0
            low_start = None
    return dict(pulses=pulses, fields=fields, lines=lines)
