"""Validate bytes written through the generated asynchronous HPS bus boundary."""
import csv
from pathlib import Path
import unittest

from recording import parse_recording


class HpsDmaTests(unittest.TestCase):
    def test_memory_capture(self):
        build = Path(__file__).resolve().parents[1] / 'sim/hps_dma'
        sessions = parse_recording((build / 'hps_dma_capture.bin').read_bytes())
        self.assertEqual([s.session_id for s in sessions], [401, 402, 403, 404, 405, 406, 409])
        self.assertEqual([s.total_seen for s in sessions], [4097, 20000, 20000, 20000, 0, 17, 513])
        expected = {s.session_id: [] for s in sessions}
        with (build / 'hps_dma_expected.csv').open() as file:
            for sid, index, value in csv.reader(file):
                expected[int(sid)].append((int(index), int(value)))
        for session in sessions:
            self.assertEqual(session.samples, expected[session.session_id])
            self.assertEqual(session.total_dropped > 0, session.session_id in (403, 404))


if __name__ == '__main__':
    unittest.main()
