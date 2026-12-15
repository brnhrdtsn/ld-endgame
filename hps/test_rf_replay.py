import hashlib
import json
from pathlib import Path
import struct
import tempfile
import unittest

from hps.rf_replay import prepare, upload


class Registers:
    def __init__(self, samples=32):
        self.regs = {0: 0x52465031, 4: 24, 8: 0, 16: 2, 20: samples,
                     24: 1000, 28: 40000000, 64: 0}
        self.staged = {}; self.words = []; self.writes = []; self.stall = False

    def read32(self, offset):
        return self.regs[offset]

    def write32(self, offset, value):
        self.writes.append((offset, value))
        if offset >= 32:
            self.staged[offset] = value
        elif offset == 8:
            self.number = value
        elif value == 1:
            assert self.number == len(self.words)
            assert len(self.staged) == 8
            self.words.append(struct.pack('<8I', *(self.staged[a] for a in range(32, 64, 4))))
            self.staged.clear()
            if self.stall:
                self.regs[4] |= 1
            else:
                self.regs[8] += 1
        elif value == 2:
            assert self.number == self.regs[20]//16
            self.regs[4] |= 32


class ReplayTests(unittest.TestCase):
    def clip(self, directory, encoding, samples):
        if encoding == 'lds':
            data = b''.join(sum(v << shift for v, shift in zip(samples[i:i+4], (30,20,10,0))).to_bytes(5, 'big')
                            for i in range(0, len(samples), 4))
        else:
            data = struct.pack('<'+'h'*len(samples), *(v*64-32768 for v in samples))
        meta = dict(format=encoding, start_sample=1000, samples=len(samples),
                    sample_rate_hz=40000000, bytes=len(data), sha256=hashlib.sha256(data).hexdigest())
        (directory/'payload.rf').write_bytes(data)
        (directory/'manifest.json').write_text(json.dumps(dict(status='received', metadata=meta, playback_started=False)))
        return meta

    def test_formats_and_upload(self):
        samples = [0, 1023, 511, 512]*8
        for encoding in ('lds', 's16'):
            with tempfile.TemporaryDirectory() as tmp:
                directory = Path(tmp)
                self.clip(directory, encoding, samples)
                meta, codes = prepare(directory)
                self.assertEqual(codes, struct.pack('<32H', *samples))
                io = Registers()
                self.assertTrue(upload(io, meta, codes)['start_accepted'])
                self.assertEqual(b''.join(io.words), codes)
                with self.assertRaises(RuntimeError): upload(io, meta, codes)

    def test_bad_payload_before_any_mmio(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            self.clip(directory, 'lds', [0]*32)
            (directory/'payload.rf').write_bytes(b'wrong')
            with self.assertRaises(ValueError): prepare(directory)

    def test_lossy_s16_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            meta = self.clip(directory, 's16', [0]*32)
            data = b'\x01\x80' + (directory/'payload.rf').read_bytes()[2:]
            meta['sha256'] = hashlib.sha256(data).hexdigest()
            (directory/'payload.rf').write_bytes(data)
            (directory/'manifest.json').write_text(json.dumps(dict(status='received', metadata=meta, playback_started=False)))
            with self.assertRaises(ValueError): prepare(directory)

    def test_identity_geometry_reset_and_used_epoch(self):
        meta = dict(samples=32, start_sample=1000, sample_rate_hz=40000000)
        for offset, value in ((0,0), (20,16), (24,0), (64,1), (28,1), (4,0), (4,26), (4,28), (8,1)):
            io = Registers(); io.regs[offset] = value
            with self.assertRaises((ValueError, RuntimeError)): upload(io, meta, bytes(64))
            self.assertFalse(io.writes)

    def test_timeout_does_not_retry_or_start(self):
        io = Registers(); io.stall = True
        with self.assertRaises(TimeoutError):
            upload(io, dict(samples=32, start_sample=1000, sample_rate_hz=40000000), bytes(64), timeout=.001)
        self.assertEqual(len(io.words), 1)
        self.assertNotIn((12, 2), io.writes)


if __name__ == '__main__': unittest.main()
