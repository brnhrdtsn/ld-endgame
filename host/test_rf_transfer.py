import hashlib
import json
from pathlib import Path
import socket
import struct
import tempfile
import threading
import unittest

from host import rf_transfer as rf


class TransferTests(unittest.TestCase):
    def setUp(self):
        base = Path(__file__).resolve().parents[1] / 'tmp' / 'rf-transfer-tests'
        base.mkdir(parents=True, exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(dir=base)
        self.root = Path(self.temp.name)
        self.spool = self.root / 'spool'
        self.errors = []

    def tearDown(self):
        self.temp.cleanup()

    def receiver(self, limit=rf.DEFAULT_LIMIT):
        client, server = socket.socketpair()
        client.settimeout(3)
        server.settimeout(1)

        def run():
            with server:
                try:
                    rf.receive_clip(server, self.spool, limit)
                except (OSError, ValueError) as exc:
                    self.errors.append(exc)

        thread = threading.Thread(target=run)
        thread.start()
        self.addCleanup(client.close)
        self.addCleanup(thread.join, 3)
        return client, thread

    def metadata(self, blob, **changes):
        return dict(dict(format='lds', sample_rate_hz=40_000_000, start_sample=0,
                         samples=len(blob) // 5 * 4, bytes=len(blob),
                         sha256=hashlib.sha256(blob).hexdigest()), **changes)

    def no_clip(self, thread):
        thread.join(3)
        self.assertFalse(thread.is_alive())
        self.assertTrue(self.errors)
        self.assertEqual(list(self.spool.iterdir()) if self.spool.exists() else [], [])

    def test_both_formats_excerpt_and_receipt(self):
        for encoding, blob, start, count, expected in [
            ('lds', bytes(range(25)), 4, 12, bytes(range(5, 20))),
            ('s16', struct.pack('<5h', -32768, -1, 0, 1, 32767), 1, 3,
             struct.pack('<3h', -1, 0, 1))]:
            path = self.root / ('source.' + encoding)
            path.write_bytes(blob)
            client, thread = self.receiver()
            with client:
                receipt = rf.send_clip(client, path, encoding, start, count)
            thread.join(3)
            self.assertFalse(self.errors)
            self.assertFalse(receipt['playback_started'])
            saved = Path(receipt['directory'])
            self.assertEqual((saved / 'payload.rf').read_bytes(), expected)
            self.assertEqual(json.loads((saved / 'manifest.json').read_text())['metadata'], receipt['metadata'])
            self.assertEqual(path.read_bytes(), blob)

    def test_fragmented_header_and_payload(self):
        blob = bytes(range(100))
        client, thread = self.receiver()
        header = json.dumps(self.metadata(blob)).encode()
        for value in rf.PREFIX.pack(rf.MAGIC, len(header)) + header:
            client.sendall(bytes([value]))
        self.assertEqual(rf.read_json(client), {'status': 'ready'})
        for value in blob:
            client.sendall(bytes([value]))
        client.shutdown(socket.SHUT_WR)
        self.assertEqual(rf.read_json(client)['status'], 'received')
        thread.join(3)
        self.assertFalse(self.errors)

    def test_corruption_truncation_and_extra_bytes(self):
        blob = bytes(range(100))
        for payload in [blob[:-1], b'X' + blob[1:], blob + b'X']:
            self.errors.clear()
            client, thread = self.receiver()
            rf.write_json(client, self.metadata(blob))
            self.assertEqual(rf.read_json(client)['status'], 'ready')
            client.sendall(payload)
            client.shutdown(socket.SHUT_WR)
            self.assertEqual(rf.read_json(client)['status'], 'error')
            self.no_clip(thread)

    def test_timeout_removes_partial(self):
        client, thread = self.receiver()
        rf.write_json(client, self.metadata(bytes(100)))
        self.assertEqual(rf.read_json(client)['status'], 'ready')
        self.assertEqual(rf.read_json(client)['status'], 'error')
        self.no_clip(thread)

    def test_rejects_limit_and_inconsistent_metadata_before_ready(self):
        for changes in [{}, {'samples': 79}, {'sample_rate_hz': 39_000_000},
                        {'bytes': True}, {'start_sample': -4}, {'format': 'u16'},
                        {'sha256': 'g' * 64}, {'filename': '../outside'}]:
            self.errors.clear()
            client, thread = self.receiver(limit=50 if not changes else 1000)
            rf.write_json(client, self.metadata(bytes(100), **changes))
            self.assertEqual(rf.read_json(client)['status'], 'error')
            self.no_clip(thread)

    def test_bad_protocol_and_duplicate_keys(self):
        for packet in [rf.PREFIX.pack(b'INVALID!', 1),
                       rf.PREFIX.pack(rf.MAGIC, rf.MAX_JSON + 1),
                       rf.PREFIX.pack(rf.MAGIC, 13) + b'{"a":1,"a":2}']:
            self.errors.clear()
            client, thread = self.receiver()
            client.sendall(packet)
            self.assertEqual(rf.read_json(client)['status'], 'error')
            self.no_clip(thread)

    def test_source_extent_errors(self):
        for encoding, blob, start, count in [('lds', bytes(5), 1, 4),
                                             ('lds', bytes(6), 0, 4),
                                             ('s16', bytes(10), 0, 6)]:
            path = self.root / 'bad.rf'
            path.write_bytes(blob)
            with self.assertRaises(rf.TransferError):
                rf.send_clip(None, path, encoding, start, count)


if __name__ == '__main__':
    unittest.main()
