"""Offline hypothesis: require two missed moving repeat markers to unlock."""
from decoder.ivtc_candidate import Cadence,Decision

class ConfidentPhase(Cadence):
    def clear(self):
        super().clear();self.misses=0

    def step(self,repeat,moving,previous_good,next_good,valid=True):
        if not valid or (repeat and moving):
            self.clear();return Decision()
        self.repeats=((self.repeats<<1)|int(repeat))&32767
        self.moving=((self.moving<<1)|int(moving))&32767
        self.age=min(15,self.age+1)
        if self.locked:
            self.phase=(self.phase+1)%5
            if self.phase==4:
                if repeat:self.misses=0
                elif moving:
                    self.misses+=1
                    if self.misses>=2:self.locked=False;self.misses=0
        elif self.age==15:
            matches=[]
            for offset in range(5):
                mask=sum(1<<k for k in range(offset,15,5))
                evidence=all(((self.moving>>(5*j))&31).bit_count()>=2 for j in range(3))
                if self.repeats==mask and not self.moving&mask and evidence:matches.append((4+offset)%5)
            if len(matches)==1:self.phase=matches[0];self.locked=True;self.misses=0
        use_next=self.phase in (1,3)
        safe=next_good if use_next else previous_good
        if not(self.locked and safe):return Decision()
        return Decision(True,use_next,use_next,self.phase)
