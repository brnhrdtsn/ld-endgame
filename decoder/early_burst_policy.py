"""Offline bounded recovery policy. Filtered results never establish history."""
from decoder.fixed_burst import wrap
class Recovery:
 def __init__(self):
  self.previous=None;self.anchor=None;self.bad=0;self.epoch=None
 def step(self, *, line, epoch, raw, candidate, supported=True, discontinuity=False, max_gap=0, total_bad=0, peak_ire=0, peak_limit=64):
  connected=self.previous is not None and epoch==self.epoch and 2422<=line-self.previous<=2662 and not discontinuity
  if not connected:self.anchor=None;self.bad=0
  self.previous=line;self.epoch=epoch
  if not supported:
   self.anchor=None;self.bad=0
   return dict(good=False,recovered=False,phase=raw['phase'])
  if raw['good']:
   self.anchor=raw['phase'];self.bad=0
   return dict(good=True,recovered=False,phase=raw['phase'])
  self.bad+=1
  ok=bool(self.anchor is not None and self.bad<=2 and candidate['good'] and max_gap<=3 and total_bad<=6 and peak_ire<=peak_limit and abs(wrap(candidate['phase']-wrap(self.anchor+self.bad*32768)))<=2048)
  return dict(good=ok,recovered=ok,phase=candidate['phase'] if ok else raw['phase'])
