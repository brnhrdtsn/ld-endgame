"""Offline experiment: retain cadence phase through bounded unsafe matches.

Output safety still uses the original comb thresholds. This is not fitted RTL.
"""
from decoder.ivtc_candidate import Cadence, Decision


class PhaseHold(Cadence):
    def __init__(self, limit=2):
        self.limit = limit
        super().__init__()

    def clear(self):
        super().clear()
        self.veto_run = 0

    def step(self, repeat, moving, previous_good, next_good, valid=True):
        was_locked, old_phase = self.locked, self.phase
        old_repeats, old_moving, old_age = self.repeats, self.moving, self.age
        veto_run = self.veto_run
        decision = super().step(repeat, moving, previous_good, next_good, valid)
        phase = (old_phase + 1) % 5
        pair_good = next_good if phase in (1, 3) else previous_good
        isolated_veto = (was_locked and valid and not (repeat and moving)
                         and not (phase == 4 and moving) and not pair_good)
        if isolated_veto and veto_run < self.limit:
            self.repeats = ((old_repeats << 1) | int(repeat)) & 32767
            self.moving = ((old_moving << 1) | int(moving)) & 32767
            self.age = min(15, old_age + 1)
            self.phase, self.locked = phase, True
            self.veto_run = veto_run + 1
            # Remembering phase never permits this rejected pair to be woven.
            return Decision()
        self.veto_run = 0
        return decision
