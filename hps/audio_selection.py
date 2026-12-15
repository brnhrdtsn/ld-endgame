"""Audio preference policy. Observations are decoder evidence, never amplitude.

Source is selected at disc start and remains fixed until restart. No MMIO: the playback owner must execute mute/quiesce/new epoch/prefill and
acknowledge success before selected changes. Timers use monotonic seconds.
"""
from dataclasses import dataclass
import math

SOURCES = ("digital", "analog", "ac3", "dts")

@dataclass
class Evidence:
    seen: float = -math.inf
    since: float = 0.0
    playable: bool = False
    reason: str = "Not observed"

class AudioSelection:
    def __init__(self, preference="digital", qualify=2.0, stale=0.5):
        if preference not in SOURCES:
            raise ValueError("Unknown audio preference")
        if not all(math.isfinite(x) and x > 0 for x in (qualify, stale)):
            raise ValueError("Positive finite timing bounds required")
        self.preference = preference
        self.qualify, self.stale = qualify, stale
        self.evidence = {s: Evidence() for s in SOURCES}
        self.selected = None
        self.disc_preference = None
        self.last_time = -math.inf
        self.epoch = -1

    def _time(self, now):
        if not math.isfinite(now) or now < self.last_time:
            raise ValueError("Monotonic time required")
        self.last_time = now

    def restart(self, epoch, now):
        self._time(now)
        if type(epoch) is not int or epoch <= self.epoch:
            raise ValueError("A newer stream epoch is required")
        self.epoch = epoch
        self.evidence = {s: Evidence() for s in SOURCES}
        self.selected = None
        self.disc_preference = None

    def prefer(self, preference):
        if preference not in SOURCES:
            raise ValueError("Unknown audio preference")
        self.preference = preference

    def observe(self, source, *, epoch, locked, decoded, supported, now):
        self._time(now)
        if source not in SOURCES or epoch != self.epoch or self.epoch < 0:
            raise ValueError("Unknown source or stale stream epoch")
        if any(type(x) is not bool for x in (locked, decoded, supported)):
            raise ValueError("Explicit decoder evidence required")
        e = self.evidence[source]
        playable = locked and decoded and supported
        if playable != e.playable or now - e.seen > self.stale:
            e.since = now
        e.playable, e.seen = playable, now
        e.reason = ("Unsupported or unclassified format" if not supported else
                    "No carrier/decoder lock" if not locked else
                    "Decoder not producing valid audio" if not decoded else "Valid decoded audio")

    def _qualified(self, source, now):
        e = self.evidence[source]
        return e.playable and now - e.seen <= self.stale and now - e.since >= self.qualify

    def target(self, now):
        self._time(now)
        preferred = self.preference
        order = (preferred, *(s for s in SOURCES if s != preferred))
        candidate = next((s for s in order if self._qualified(s, now)), None)
        if self.selected is None:
            return candidate
        # Once acknowledged, the source is fixed for this disc. Loss mutes;
        # preference changes and fallback are evaluated on the next restart.
        return self.selected

    def acknowledge(self, source, *, epoch, now):
        """Only after hardware transition succeeds; failure must stay muted.

        Caller serializes observations, transitions and acknowledgements. Recheck
        target after prefill; a stale preference/epoch must not unmute old PCM.
        """
        if epoch != self.epoch or self.epoch < 0 or source not in (*SOURCES, None):
            raise ValueError("Invalid switch acknowledgement")
        if source != self.target(now):
            raise ValueError("Obsolete switch acknowledgement")
        if source is not None and not self._qualified(source, now):
            raise ValueError("Source no longer qualified")
        if self.selected is None and source is not None:
            self.disc_preference = self.preference
        self.selected = source

    def status(self, now):
        target = self.target(now)
        return dict(preference=self.preference, selected=self.selected, target=target,
                    epoch=self.epoch, active_preference=self.disc_preference, sources={s: dict(
                        available=self._qualified(s, now),
                        reason=("Not observed" if e.seen == -math.inf else
                                "Status expired" if now - e.seen > self.stale else e.reason))
                        for s, e in self.evidence.items()},
                    fallback=self.selected is not None and self.selected != self.disc_preference,
                    must_mute=self.selected is None or not (
                        self.evidence[self.selected].playable and
                        now - self.evidence[self.selected].seen <= self.stale))
