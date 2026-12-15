"""Transport tests for experimental continuous RF capture; no hardware claims."""

from dataclasses import replace
import io
import socket
import threading
import tempfile
import unittest

from host.rf_capture_wire import (
    CaptureError, Frame, START, DATA, END, HARDWARE, SYNTHETIC, HEADER,
    MAX_SAMPLES, UINT64_MAX, encode, pack_samples, receive,
)


class Fragmented:
    def __init__(self, data, limit=7):
        self.data = io.BytesIO(data)
        self.limit = limit

    def recv(self, size):
        return self.data.read(min(size, self.limit))


class WireTests(unittest.TestCase):
    def setUp(self):
        self.payload = pack_samples([0, 1, 512, 1023])
        self.frames = [Frame(START, SYNTHETIC, 42, 0, 100, 40_000_000),
                       Frame(DATA, SYNTHETIC, 42, 1, 100, 40_000_000,
                             4, self.payload),
                       Frame(END, SYNTHETIC, 42, 2, 104, 40_000_000)]

    def stream(self, frames=None):
        return b''.join(encode(f) for f in (frames or self.frames))

    def check_bad(self, data):
        with self.assertRaises(CaptureError):
            receive(Fragmented(data), io.BytesIO(), expected_provenance=SYNTHETIC)

    def test_packing_independent_golden(self):
        self.assertEqual(self.payload.hex(), '00001803ff')

    def test_fragmentation(self):
        for size in (1, 7, 80, 65536):
            with self.subTest(size=size):
                sink = io.BytesIO()
                result = receive(Fragmented(self.stream(), size), sink,
                                 expected_provenance=SYNTHETIC)
                self.assertEqual(sink.getvalue(), self.payload)
                self.assertEqual(result['samples'], 4)
                self.assertEqual(result['provenance'], 'synthetic')

    def test_all_truncation_positions(self):
        data = self.stream()
        for cut in range(len(data)):
            with self.subTest(cut=cut):
                self.check_bad(data[:cut])

    def test_header_and_payload_corruption(self):
        data = self.stream()
        for byte in range(len(data)):
            with self.subTest(byte=byte):
                damaged = bytearray(data)
                damaged[byte] ^= 1
                self.check_bad(bytes(damaged))

    def test_valid_checksum_invalid_semantics(self):
        cases = [dict(first=101), dict(sequence=2), dict(session=43),
                 dict(flags=HARDWARE), dict(flags=3), dict(rate=20_000_000),
                 dict(dropped=1), dict(overruns=1), dict(samples=3),
                 dict(samples=MAX_SAMPLES + 4), dict(first=UINT64_MAX - 2),
                 dict(samples=8), dict(kind=START), dict(kind=99)]
        for change in cases:
            with self.subTest(change=change):
                frames = self.frames.copy()
                frames[1] = replace(frames[1], **change)
                self.check_bad(self.stream(frames))

    def test_duplicate_and_missing_blocks(self):
        self.check_bad(self.stream([self.frames[0], self.frames[1],
                                    self.frames[1], self.frames[2]]))
        self.check_bad(self.stream([self.frames[0], self.frames[2]]))

    def test_overflow_at_end(self):
        self.check_bad(self.stream(self.frames[:2] + [
            replace(self.frames[2], overruns=1)]))

    def test_trailing_bytes(self):
        self.check_bad(self.stream() + b'x')

    def test_synthetic_not_hardware(self):
        with self.assertRaises(CaptureError):
            receive(Fragmented(self.stream()), io.BytesIO())

    def test_disk_failure(self):
        class FailedSink:
            def write(self, data):
                raise OSError('disk full')
        with self.assertRaises(OSError):
            receive(Fragmented(self.stream()), FailedSink(),
                    expected_provenance=SYNTHETIC)

    def test_short_write(self):
        class ShortSink:
            def write(self, data):
                return len(data) - 1
        with self.assertRaises(CaptureError):
            receive(Fragmented(self.stream()), ShortSink(),
                    expected_provenance=SYNTHETIC)

    def test_tcp_multiblock_disk(self):
        # 64 full blocks = 16,777,216 samples / 20 MiB, then a short final block.
        # Independent bytes for four extremal samples; no packer under test.
        payload = bytes.fromhex('003ff003ff') * (MAX_SAMPLES // 4)
        block_count = 64
        with socket.socket() as listener, tempfile.TemporaryFile() as sink:
            listener.bind(('127.0.0.1', 0))
            listener.listen(1)
            listener.settimeout(10)
            errors = []

            def sender():
                try:
                    with socket.create_connection(listener.getsockname(), 10) as conn:
                        conn.sendall(encode(self.frames[0]))
                        first = 100
                        for index in range(block_count):
                            conn.sendall(encode(Frame(
                                DATA, SYNTHETIC, 42, index + 1, first,
                                40_000_000, MAX_SAMPLES, payload)))
                            first += MAX_SAMPLES
                        conn.sendall(encode(Frame(DATA, SYNTHETIC, 42,
                            block_count + 1, first, 40_000_000, 4, self.payload)))
                        conn.sendall(encode(Frame(END, SYNTHETIC, 42,
                            block_count + 2, first + 4, 40_000_000)))
                        conn.shutdown(socket.SHUT_WR)
                except Exception as error:
                    errors.append(error)

            thread = threading.Thread(target=sender)
            thread.start()
            try:
                conn, _ = listener.accept()
                with conn:
                    conn.settimeout(10)
                    result = receive(conn, sink, expected_provenance=SYNTHETIC)
                self.assertEqual(result['samples'], block_count * MAX_SAMPLES + 4)
                self.assertEqual(result['blocks'], block_count + 1)
                sink.seek(0)
                for _ in range(block_count):
                    self.assertEqual(sink.read(len(payload)), payload)
                self.assertEqual(sink.read(), self.payload)
            finally:
                thread.join(11)
            self.assertFalse(thread.is_alive())
            self.assertEqual(errors, [])

    def test_tcp_loopback(self):
        with socket.socket() as listener:
            listener.bind(('127.0.0.1', 0))
            listener.listen(1)
            listener.settimeout(5)
            errors = []

            def sender():
                try:
                    with socket.create_connection(listener.getsockname(), 5) as conn:
                        for byte in self.stream():
                            conn.sendall(bytes([byte]))
                        conn.shutdown(socket.SHUT_WR)
                except Exception as error:
                    errors.append(error)

            thread = threading.Thread(target=sender)
            thread.start()
            try:
                conn, _ = listener.accept()
                with conn:
                    conn.settimeout(5)
                    sink = io.BytesIO()
                    result = receive(conn, sink, expected_provenance=SYNTHETIC)
                self.assertEqual(result['samples'], 4)
                self.assertEqual(sink.getvalue(), self.payload)
            finally:
                thread.join(6)
            self.assertFalse(thread.is_alive())
            self.assertEqual(errors, [])


if __name__ == '__main__':
    unittest.main()
