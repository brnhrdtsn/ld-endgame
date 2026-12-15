import socket
import tempfile
import threading
import unittest
from pathlib import Path

from host.rf_stream import send, receive
from hps.rf_stream_backend import StreamBackend, prepare_epoch


class FakeIO:
    """Register-contract model, not hardware throughput evidence."""
    def __init__(self):
        self.reg = {0: 0x52465331, 4: 136, 28: 2, 32: 16, 36: 0, 40: 0, 44: 0}
        self.commands, self.payloads = [], []
        self.complete = True
        self.bad_ack = False

    def read32(self, offset):
        return self.reg[offset]

    def write32(self, offset, value):
        self.reg[offset] = value
        if offset == 24:
            self.commands.append(value)
            if value == 1:
                self.reg[4] |= 65
            elif value == 2:
                self.reg[4] |= 32
                if self.reg[20] and self.complete:
                    self.reg[4] |= 16
            elif value == 3:
                self.reg[4] |= 4

    def write_lds(self, payload):
        self.payloads.append(payload)
        self.reg[40], self.reg[44] = self.reg[8] + int(self.bad_ack), self.reg[12]
        self.reg[4] &= ~1
        if self.reg[20] and self.reg[4] & 32 and self.complete:
            self.reg[4] |= 16


class StreamTests(unittest.TestCase):
    def test_prepare_epoch(self):
        io = FakeIO()
        self.assertFalse(prepare_epoch(io))
        io.reg[4] = 120
        io.reg[48] = 0
        with self.assertRaises(RuntimeError): prepare_epoch(io)
        io.reg[48] = 0x52535431
        io.reg[4] = 104
        with self.assertRaises(RuntimeError): prepare_epoch(io)
        for previous in (120, 102):
            io.reg[4] = previous
            original = io.write32
            def restart(offset, value):
                self.assertEqual((offset, value), (24, 4))
                io.reg[4] = 136
            io.write32 = restart
            self.assertTrue(prepare_epoch(io))
            io.write32 = original
        io.reg[4] = 120
        with self.assertRaises(TimeoutError): prepare_epoch(io, timeout=0.002)

    def test_socket_stream_many_banks(self):
        # Exercise real transport + backend, including a short final bank.
        codes = list(range(240))
        raw = b''.join(sum(v << shift for v, shift in zip(codes[i:i+4], (30, 20, 10, 0))).to_bytes(5, 'big')
                       for i in range(0, len(codes), 4))
        io = FakeIO()
        backend = StreamBackend(io, 16, 32)
        errors = []
        with tempfile.TemporaryDirectory() as folder, _sockets() as pair:
            path = Path(folder)/'test.lds'
            path.write_bytes(raw)
            a, b = pair
            def receiver():
                try:
                    result = receive(b, backend, 16, 32)
                    self.assertTrue(result['playback_completed'])
                except BaseException as error:
                    errors.append(error)
                    b.close()
            thread = threading.Thread(target=receiver)
            thread.start()
            result = send(a, path, 16, len(codes), 32, source_first=0)
            thread.join(3)
            self.assertFalse(thread.is_alive())
            self.assertFalse(errors, errors)
        self.assertEqual(b''.join(io.payloads), raw)
        self.assertEqual(result['chunks'], 8)
        self.assertEqual(io.commands, [1, 1, 2] + [1]*6)

    def test_identity_and_used_epoch(self):
        for offset, value in ((0, 0x52465031), (28, 3), (32, 32), (4, 72)):
            io = FakeIO(); io.reg[offset] = value
            with self.assertRaises((ValueError, RuntimeError)):
                StreamBackend(io, 16, 32)
            self.assertEqual(io.commands, [])

    def test_short_eof_and_missing_completion(self):
        for complete in (True, False):
            io = FakeIO(); io.complete = complete
            backend = StreamBackend(io, 16, 32, timeout=0.002)
            bank = backend.acquire(0, 16, 16, True)
            backend.seal(bank, 0, 16, 16, True, bytes(20))
            if complete:
                backend.finish()
            else:
                with self.assertRaises(TimeoutError): backend.finish()
                backend.abort(); backend.abort()
                self.assertEqual(io.commands.count(3), 1)

    def test_bad_order_ack_and_fault(self):
        io = FakeIO(); backend = StreamBackend(io, 16, 32)
        with self.assertRaises(ValueError): backend.acquire(1, 16, 32, False)
        bank = backend.acquire(0, 16, 32, False)
        io.bad_ack = True
        with self.assertRaises(RuntimeError): backend.seal(bank, 0, 16, 32, False, bytes(40))
        backend.abort()
        with self.assertRaises(RuntimeError): backend._status()

    def test_missing_bank_credit_never_submits(self):
        io = FakeIO(); io.reg[4] = 8
        backend = StreamBackend(io, 16, 32, timeout=0.002)
        with self.assertRaises(TimeoutError): backend.acquire(0, 16, 32, False)
        self.assertEqual(io.commands, [])


class _sockets:
    def __enter__(self):
        self.pair = socket.socketpair()
        for sock in self.pair: sock.settimeout(3)
        return self.pair
    def __exit__(self, *args):
        for sock in self.pair: sock.close()


if __name__ == '__main__': unittest.main()
