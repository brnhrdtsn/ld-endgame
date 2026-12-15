"""Offline only: extend veto hold only with fresh 15-field cadence evidence."""
from decoder.ivtc_phase_hold import PhaseHold
from decoder.ivtc_candidate import Decision

class EvidenceHold(PhaseHold):
    def step(self, repeat, moving, previous_good, next_good, valid=True):
        was_locked, phase = self.locked, (self.phase + 1) % 5
        repeats = ((self.repeats << 1) | int(repeat)) & 32767
        motion = ((self.moving << 1) | int(moving)) & 32767
        age = min(15, self.age + 1)
        mask = sum(1 << k for k in range((phase - 4) % 5, 15, 5))
        supported = (age == 15 and repeats == mask and not repeats & motion
                     and all(((motion >> (5*j)) & 31).bit_count() >= 2 for j in range(3)))
        pair_good = next_good if phase in (1, 3) else previous_good
        hold = (was_locked and valid and not (repeat and moving)
                and not (phase == 4 and moving) and not pair_good and supported)
        result = super().step(repeat, moving, previous_good, next_good, valid)
        if hold:
            self.repeats, self.moving, self.age = repeats, motion, age
            self.phase, self.locked, self.veto_run = phase, True, 2
            return Decision()
        return result
