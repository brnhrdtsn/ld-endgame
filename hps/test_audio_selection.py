import unittest
from hps.audio_selection import AudioSelection

class SelectionTests(unittest.TestCase):
    def setUp(self):
        self.p = AudioSelection()
        self.p.restart(1, 0)

    def feed(self, first, last, digital=True, analog=True):
        for tick in range(first, last + 1):
            now = tick / 10
            for source, good in (("digital", digital), ("analog", analog)):
                self.p.observe(source, epoch=1, locked=good, decoded=good, supported=True, now=now)
            self.p.target(now)

    def choose(self, source, now):
        self.assertEqual(self.p.target(now), source)
        self.p.acknowledge(source, epoch=1, now=now)

    def test_preference_both_available(self):
        self.feed(0, 20)
        self.choose("digital", 2)
        self.assertFalse(self.p.status(2)["fallback"])

    def test_fallback_both_directions(self):
        for preferred, available in (("digital", "analog"), ("analog", "digital")):
            self.setUp()
            self.p.prefer(preferred)
            self.feed(0, 20, digital=available == "digital", analog=available == "analog")
            self.choose(available, 2)
            self.assertTrue(self.p.status(2)["fallback"])

    def test_silence_is_not_an_input(self):
        self.feed(0, 30)
        self.choose("digital", 3)
        self.assertFalse(self.p.status(3)["must_mute"])

    def test_no_supported_source_stays_muted(self):
        self.feed(0, 30, False, False)
        self.assertIsNone(self.p.target(3))
        self.assertTrue(self.p.status(3)["must_mute"])

    def test_transient_loss_mutes_without_source_chatter(self):
        self.feed(0, 20)
        self.choose("digital", 2)
        self.feed(21, 23, False, True)
        self.assertEqual(self.p.target(2.3), "digital")
        self.assertTrue(self.p.status(2.3)["must_mute"])
        self.feed(24, 26)
        self.assertEqual(self.p.target(2.6), "digital")
        self.assertFalse(self.p.status(2.6)["must_mute"])

    def test_source_stays_fixed_until_next_disc(self):
        self.feed(0, 20)
        self.choose("digital", 2)
        self.p.prefer("analog")
        self.feed(21, 60, False, True)
        self.assertEqual(self.p.target(6), "digital")
        self.assertEqual(self.p.status(6)["active_preference"], "digital")
        self.assertFalse(self.p.status(6)["fallback"])
        self.assertTrue(self.p.status(6)["must_mute"])
        self.p.restart(2, 7)
        for tick in range(70, 91):
            for source in ("analog", "digital"):
                self.p.observe(source, epoch=2, locked=True, decoded=True, supported=True, now=tick/10)
        self.assertEqual(self.p.target(9), "analog")

    def test_stale_evidence_never_qualifies(self):
        self.feed(0, 20)
        self.assertIsNone(self.p.target(3))
        self.p.observe("digital", epoch=1, locked=True, decoded=True, supported=True, now=3)
        self.assertIsNone(self.p.target(3))  # Must reacquire qualification.

    def test_unsupported_payload_immediately_requests_mute(self):
        self.feed(0, 20)
        self.choose("digital", 2)
        self.p.observe("digital", epoch=1, locked=True, decoded=True, supported=False, now=2.1)
        self.assertTrue(self.p.status(2.1)["must_mute"])
        self.assertFalse(self.p.status(2.1)["sources"]["digital"]["available"])

    def test_acknowledgement_and_preference_race(self):
        self.feed(0, 20)
        self.assertIsNone(self.p.selected)  # A decision is not a completed switch.
        self.p.prefer("analog")
        with self.assertRaises(ValueError):
            self.p.acknowledge("digital", epoch=1, now=2)
        self.choose("analog", 2)

    def test_restart_discards_all_old_evidence(self):
        self.feed(0, 20)
        self.choose("digital", 2)
        self.p.restart(2, 3)
        self.assertIsNone(self.p.target(3))
        with self.assertRaises(ValueError):
            self.p.observe("digital", epoch=1, locked=True, decoded=True, supported=True, now=3)
        with self.assertRaises(ValueError):
            self.p.acknowledge("digital", epoch=1, now=3)
        with self.assertRaises(ValueError):
            self.p.restart(2, 3)

    def test_ac3_preference_and_fallback(self):
        self.p.prefer("ac3")
        for tick in range(0, 21):
            now = tick / 10
            self.p.observe("ac3", epoch=1, locked=True, decoded=True, supported=True, now=now)
            self.p.observe("analog", epoch=1, locked=True, decoded=True, supported=True, now=now)
            self.p.target(now)
        self.choose("ac3", 2)
        self.assertFalse(self.p.status(2)["fallback"])

    def test_dts_preference_and_fallback(self):
        self.p.prefer("dts")
        for tick in range(0, 21):
            now = tick / 10
            self.p.observe("dts", epoch=1, locked=True, decoded=True, supported=True, now=now)
            self.p.observe("digital", epoch=1, locked=True, decoded=True, supported=True, now=now)
            self.p.target(now)
        self.choose("dts", 2)
        self.assertFalse(self.p.status(2)["fallback"])

    def test_invalid_inputs(self):
        with self.assertRaises(ValueError): self.p.prefer("mpeg")
        with self.assertRaises(ValueError): self.p.target(float("nan"))
        with self.assertRaises(ValueError): self.p.target(-1)
        with self.assertRaises(ValueError):
            self.p.observe("analog", epoch=1, locked=1, decoded=True, supported=True, now=0)

if __name__ == "__main__": unittest.main()
