"""Simulation-only startup contract for a trusted configuration coordinator.

Events here represent independently established facts, not HPS register reads.
No production firmware imports this model and no event unlocks the built gate.
"""
from dataclasses import dataclass
from enum import Enum, auto


class State(Enum):
    LOCKED = auto()
    ISOLATED = auto()
    CONFIGURING = auto()
    READY = auto()
    RELEASE_PENDING = auto()
    LIVE = auto()
    FAULT = auto()


class ContractError(RuntimeError):
    pass


@dataclass(frozen=True)
class Permit:
    configuration: int
    processor_boot: int
    serial: int


class StartupContract:
    """Reference ordering model, not an implementation of trusted evidence.

    A real coordinator must retain/invalidate state across CPU restart, identify
    full configuration completion, and prove hard-bridge isolation. This Python
    object merely supplies those semantics for simulation. Permits are labels,
    not cryptographic credentials, and this object is not a security boundary.
    """

    def __init__(self):
        self.state = State.LOCKED
        self.configuration = 0
        self.processor_boot = 0
        self.serial = 0
        self._permit = None

    def _reject(self, message):
        self._permit = None
        self.state = State.FAULT
        raise ContractError(message)

    def processor_restart(self):
        """Restart invalidates permission; it never establishes freshness."""
        self.processor_boot += 1
        self._permit = None
        self.state = State.LOCKED

    def fault(self):
        self._permit = None
        self.state = State.FAULT

    def isolation_confirmed(self):
        """Model a completed drain or independently proven hard isolation.

        An asserted reset bit, local FPGA quarantine, CPU cache flush, and a
        timeout are NOT sufficient evidence for producing this event.
        """
        if self.state not in (State.LOCKED, State.FAULT):
            self._reject('isolation confirmation outside recovery')
        self.state = State.ISOLATED

    def begin_full_configuration(self):
        if self.state != State.ISOLATED:
            self._reject('full configuration requires confirmed isolation')
        self.configuration += 1
        self.state = State.CONFIGURING
        return self.configuration

    def configuration_completed(self, configuration, *, full, guard_clean,
                                clocks_ready, bridge_held):
        if self.state != State.CONFIGURING or configuration != self.configuration:
            self._reject('stale or unexpected configuration completion')
        if not (full and guard_clean and clocks_ready and bridge_held):
            self._reject('configuration did not establish startup prerequisites')
        self.state = State.READY

    def issue_release_permit(self):
        if self.state != State.READY:
            self._reject('release requires completed fresh configuration')
        self.serial += 1
        self._permit = Permit(self.configuration, self.processor_boot, self.serial)
        self.state = State.RELEASE_PENDING
        return self._permit

    def bridge_release_completed(self, permit, *, readback_ok):
        if self.state != State.RELEASE_PENDING or permit != self._permit:
            self._reject('stale, repeated or wrong release permit')
        self._permit = None
        if not readback_ok:
            self._reject('bridge release failed')
        self.state = State.LIVE

    def require_live(self):
        """Required before arming a memory-writing consumer, not per frame."""
        if self.state != State.LIVE:
            raise ContractError('acquisition/decoding memory path remains locked')

    def session_finished(self):
        """Ordinary stop/start does not reset bridges or reconfigure FPGA."""
        self.require_live()
