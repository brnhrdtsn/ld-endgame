import unittest

from hps.startup_contract import ContractError, Permit, StartupContract, State


def ready(model):
    model.isolation_confirmed()
    generation = model.begin_full_configuration()
    model.configuration_completed(generation, full=True, guard_clean=True,
                                  clocks_ready=True, bridge_held=True)


class StartupContractTests(unittest.TestCase):
    def test_complete_startup_and_repeated_sessions(self):
        model = StartupContract()
        ready(model)
        permit = model.issue_release_permit()
        with self.assertRaises(ContractError):
            model.require_live()
        model.bridge_release_completed(permit, readback_ok=True)
        for _ in range(10):
            model.require_live()
            model.session_finished()
        self.assertEqual(model.configuration, 1)
        self.assertEqual(model.state, State.LIVE)

    def test_no_configuration_without_hard_isolation(self):
        model = StartupContract()
        with self.assertRaises(ContractError):
            model.begin_full_configuration()
        self.assertEqual(model.state, State.FAULT)

    def test_no_release_from_reset_or_isolation_alone(self):
        for isolated in (False, True):
            with self.subTest(isolated=isolated):
                model = StartupContract()
                if isolated:
                    model.isolation_confirmed()
                with self.assertRaises(ContractError):
                    model.issue_release_permit()

    def test_each_missing_configuration_prerequisite_blocks_release(self):
        for missing in ('full', 'guard_clean', 'clocks_ready', 'bridge_held'):
            with self.subTest(missing=missing):
                model = StartupContract()
                model.isolation_confirmed()
                generation = model.begin_full_configuration()
                facts = dict(full=True, guard_clean=True, clocks_ready=True, bridge_held=True)
                facts[missing] = False
                with self.assertRaises(ContractError):
                    model.configuration_completed(generation, **facts)
                with self.assertRaises(ContractError):
                    model.issue_release_permit()

    def test_cpu_restart_invalidates_every_startup_stage(self):
        for stage in ('isolated', 'configuring', 'ready', 'pending', 'live'):
            with self.subTest(stage=stage):
                model = StartupContract()
                permit = None
                model.isolation_confirmed()
                if stage != 'isolated':
                    generation = model.begin_full_configuration()
                if stage in ('ready', 'pending', 'live'):
                    model.configuration_completed(generation, full=True, guard_clean=True,
                                                  clocks_ready=True, bridge_held=True)
                if stage in ('pending', 'live'):
                    permit = model.issue_release_permit()
                if stage == 'live':
                    model.bridge_release_completed(permit, readback_ok=True)
                model.processor_restart()
                with self.assertRaises(ContractError):
                    model.require_live()
                if permit:
                    with self.assertRaises(ContractError):
                        model.bridge_release_completed(permit, readback_ok=True)
                ready(model)
                model.bridge_release_completed(model.issue_release_permit(), readback_ok=True)
                model.require_live()

    def test_delayed_completion_from_abandoned_configuration(self):
        model = StartupContract()
        model.isolation_confirmed()
        old = model.begin_full_configuration()
        model.processor_restart()
        model.isolation_confirmed()
        new = model.begin_full_configuration()
        self.assertNotEqual(old, new)
        with self.assertRaises(ContractError):
            model.configuration_completed(old, full=True, guard_clean=True,
                                          clocks_ready=True, bridge_held=True)

    def test_permit_is_single_use(self):
        model = StartupContract()
        ready(model)
        permit = model.issue_release_permit()
        model.bridge_release_completed(permit, readback_ok=True)
        with self.assertRaises(ContractError):
            model.bridge_release_completed(permit, readback_ok=True)
        self.assertEqual(model.state, State.FAULT)

    def test_wrong_permit_and_failed_release(self):
        for wrong in (False, True):
            with self.subTest(wrong=wrong):
                model = StartupContract()
                ready(model)
                permit = model.issue_release_permit()
                if wrong:
                    permit = Permit(permit.configuration + 1, permit.processor_boot, permit.serial)
                with self.assertRaises(ContractError):
                    model.bridge_release_completed(permit, readback_ok=wrong)
                with self.assertRaises(ContractError):
                    model.require_live()

    def test_fault_invalidates_pending_permission(self):
        model = StartupContract()
        ready(model)
        permit = model.issue_release_permit()
        model.fault()
        with self.assertRaises(ContractError):
            model.bridge_release_completed(permit, readback_ok=True)


if __name__ == '__main__':
    unittest.main()
