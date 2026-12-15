from array import array
import json
import os
from pathlib import Path
import random
import tempfile
import time
import unittest
from unittest.mock import patch
import zlib
from hps.rf_snapshot import Capture, pack_file, save

class PackingTests(unittest.TestCase):
    def test_exact_codes_and_fault_rejection(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            # Every code in each lane, plus random groups across chunk boundaries.
            rng = random.Random(714)
            values = [v for v in range(1024) for _ in range(4)] + [rng.randrange(1024) for _ in range(131072)]
            raw = root / 'raw'
            raw.write_bytes(b''.join(x.to_bytes(2, 'little') for x in values))
            crc = f'{zlib.crc32(raw.read_bytes()):08x}'
            pack_file(raw, root / 'packed', crc, len(values))
            packed = (root / 'packed').read_bytes()
            unpacked = []
            for i in range(0, len(packed), 5):
                group = int.from_bytes(packed[i:i+5], 'big')
                unpacked.extend((group >> shift) & 1023 for shift in (30,20,10,0))
            self.assertEqual(values, unpacked)
            with self.assertRaises(FileExistsError): pack_file(raw, root/'packed', crc, len(values))
            with self.assertRaisesRegex(ValueError, 'checksum'): pack_file(raw, root/'bad-crc', '00000000', len(values))
            with self.assertRaisesRegex(ValueError, 'Incomplete'): pack_file(raw, root/'short', crc, len(values)+4)
            raw.write_bytes(b'\x00\x04'*4)
            with self.assertRaisesRegex(ValueError, 'padding'): pack_file(raw, root/'padding', crc, 4)

@unittest.skipIf(os.name == 'nt', 'Production file locks require Linux')
class OwnershipTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.capture = Capture(self.root/'recordings', self.root/'client')
        self.identity = 'a'*32
        self.job = self.capture.job(self.identity)
        self.job.mkdir()

    def tearDown(self): self.tmp.cleanup()

    def test_retention_download_lock_and_path_bounds(self):
        save(self.capture.root/'state.json', dict(id=self.identity, phase='ready'))
        (self.job/'capture.lds').write_bytes(b'valid test payload')
        data, lock = self.capture.download(self.identity, 'capture.lds')
        with data, lock:
            self.assertEqual(data.read(), b'valid test payload')
            with self.assertRaises(ValueError): self.capture.discard(self.identity)
            with self.assertRaises(ValueError): self.capture.start()
        for identity, name in [('../escape','capture.lds'),('b'*32,'capture.lds'),(self.identity,'../lock')]:
            with self.assertRaises(ValueError): self.capture.download(identity,name)
        with self.assertRaises(ValueError): self.capture.discard('b'*32)
        self.capture.discard(self.identity)
        self.assertEqual(self.capture.read()['phase'], 'idle')
        self.assertFalse(self.job.exists())

    def test_restart_marks_unowned_active_job_failed(self):
        save(self.capture.root/'state.json', dict(id=self.identity, phase='recording'))
        with self.capture.lock():
            self.assertEqual(Capture(self.capture.root,self.capture.client).status()['phase'], 'recording')
        self.assertEqual(self.capture.status()['phase'], 'error')
        with self.assertRaises(ValueError): self.capture.download(self.identity,'capture.lds')

    def test_actual_worker_failure_and_double_trigger(self):
        # A real child process holds the inherited lock while a mock client runs.
        self.capture.client.write_text('#!/bin/sh\nsleep 1\nexit 1\n')
        self.capture.client.chmod(0o700)
        with patch.object(Capture, 'available', return_value=True):
            state = self.capture.start()
            with self.assertRaises(ValueError): self.capture.start()
            self.assertIn(self.capture.status()['phase'], ('arming','recording'))
            deadline = time.monotonic()+10
            while self.capture.status()['phase'] not in ('ready','error'):
                self.assertLess(time.monotonic(), deadline)
                time.sleep(.05)
            self.assertEqual(self.capture.status()['phase'], 'error')
            with self.assertRaises(ValueError): self.capture.download(state['id'],'capture.lds')
            self.capture.discard(state['id'])

if __name__ == '__main__': unittest.main()
