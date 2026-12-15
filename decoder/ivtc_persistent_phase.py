"""Offline model: comb rejection does not erase established cadence phase."""
from decoder.ivtc_candidate import Cadence,Decision

class PersistentPhase(Cadence):
    def step(self,repeat,moving,previous_good,next_good,valid=True):
        decision=super().step(repeat,moving,True,True,valid)
        if decision.locked and not (next_good if decision.use_next else previous_good):
            return Decision()
        return decision
