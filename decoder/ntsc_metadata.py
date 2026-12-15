"""Conservative streaming field-slot and adjacent-line eligibility contract."""
from dataclasses import dataclass,replace


@dataclass
class Descriptor:
    line: int
    field: int
    slot: int
    parity: int
    known: bool
    good: bool
    pair: bool


class Metadata:
    def __init__(self):
        self.fields=[]; self.previous=None; self.previous_measured=False; self.previous_associated=False
        self.previous_slope=False

    def cancel(self):
        if self.previous: self.previous=replace(self.previous,good=False)
        self.previous_measured=False; self.previous_slope=False

    def field(self,start,parity,known):
        self.fields=(self.fields+[(int(start),int(parity),bool(known))])[-2:]

    def line(self,index,good=True,state=2,gap=False,restart=False,slope=True):
        candidate=next((f for f in reversed(self.fields) if f[0]<=index),None)
        known=False; slot=0; field=0; parity=0; step=0
        prev=self.previous
        if candidate:
            field,parity,parity_known=candidate
            if prev and prev.known and prev.field==field:
                delta=index-prev.line
                steps=[m for m in range(1,9) if 2422*m<=delta<=2662*m]
                if len(steps)==1:
                    step=steps[0]; slot=prev.slot+step
                    known=parity_known and slot<=261
            elif not prev or not self.previous_associated or prev.field!=field:
                delta=index-field
                slot=(delta+(0 if parity else 1271))//2542
                if delta>43863: slot=511
                known=parity_known and slot<=16 and abs(delta-(slot*2542+parity*1271))<=636
            # Losing slot identity within a field is sticky until a new event.
        pair=bool(known and good and state==2 and not gap and not restart and prev
                  and prev.known and prev.good and self.previous_measured
                  and prev.field==field and slot==prev.slot+1 and step==1 and slope and self.previous_slope)
        result=Descriptor(int(index),field,min(slot,511),parity,bool(known),bool(good),pair)
        self.previous=result; self.previous_measured=state==2; self.previous_associated=candidate is not None
        self.previous_slope=bool(slope)
        return result
