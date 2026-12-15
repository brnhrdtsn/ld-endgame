"""Experimental one-second film hold; comb veto applies only to acquisition."""
from decoder.ivtc_candidate import Cadence,Decision

class FilmHold(Cadence):
    def clear(self):
        super().clear();self.bad_markers=0

    def step(self,repeat,moving,previous_good,next_good,valid=True):
        if not valid or (repeat and moving):
            self.clear();return Decision()
        if not self.locked:
            self.bad_markers=0
            return super().step(repeat,moving,previous_good,next_good,valid)
        self.repeats=((self.repeats<<1)|int(repeat))&32767
        self.moving=((self.moving<<1)|int(moving))&32767
        self.age=min(15,self.age+1)
        self.phase=(self.phase+1)%5
        if self.phase==4:
            if moving:
                # First failed marker starts the interval; the thirteenth is
                # 60 fields later (1.001 s at 60000/1001 fields/s).
                if self.bad_markers==12:
                    self.clear();return Decision()
                self.bad_markers+=1
            else:
                # Supporting OR ambiguous evidence breaks a continuous run.
                self.bad_markers=0
        use_next=self.phase in (1,3)
        return Decision(True,use_next,use_next,self.phase)
