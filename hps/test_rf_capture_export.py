"""Reference bridge tests; source-provenance snapshots are explicitly mocked."""
import io
import struct
import unittest
import zlib

from hps.rf_capture_export import export_recording
from host.recording import HEADER, MAGIC
from host.rf_capture_wire import CaptureError, SYNTHETIC, receive


def record(kind, seq, first, values=(), dropped=0):
    count = len(values) if kind == 1 else dropped
    header = HEADER.pack(MAGIC | kind, 7, seq, first, count, 0)
    padded = list(values) + [0] * ((-len(values)) % 4)
    body = struct.pack('<' + 'H' * len(padded), *padded)
    return header + body + struct.pack('<Q', zlib.crc32(header + body))


class Connection:
    def __init__(self):
        self.output = io.BytesIO()

    def sendall(self, data):
        self.output.write(data)


class ReadConnection:
    def __init__(self, data):
        self.input = io.BytesIO(data)

    def recv(self, size):
        return self.input.read(size)


class ExportTests(unittest.TestCase):
    def status(self, *, final):
        return dict(origin_valid=True, origin=900, session=7,
                    index_fault=False, dma_fault=False, quiesced=final)

    def test_cross_record_repacking(self):
        # Original DMA records need not align to four samples.
        data = record(1, 0, 0, [0, 1, 512]) + record(1, 1, 3, [1023])
        data += record(2, 2, 4)
        conn = Connection()
        result = export_recording(io.BytesIO(data), conn, self.status,
                                  provenance=SYNTHETIC)
        sink = io.BytesIO()
        receipt = receive(ReadConnection(conn.output.getvalue()), sink,
                          expected_provenance=SYNTHETIC)
        self.assertEqual(sink.getvalue().hex(), '00001803ff')
        self.assertEqual(result['samples'], 4)
        self.assertEqual(receipt['first_sample'], 900)

    def test_loss_and_invalid_completion_never_end(self):
        clean = record(1, 0, 0, [0, 1, 2, 3]) + record(2, 1, 4)
        cases = [
            (record(1, 0, 1, [0, 1, 2, 3]), self.status),
            (record(1, 0, 0, [0, 1, 2, 3]) + record(2, 1, 4, dropped=1), self.status),
            (clean[:-1], self.status),
            (clean + b'x', self.status),
            (record(1, 0, 0, [0]) + record(2, 1, 1), self.status),
        ]
        for key, value in [('index_fault', True), ('dma_fault', True),
                           ('quiesced', False), ('session', 8), ('origin', 901)]:
            def status(*, final, key=key, value=value):
                result = self.status(final=final)
                if final:
                    result[key] = value
                return result
            cases.append((clean, status))
        for data, status in cases:
            with self.subTest(data=data[-8:], status=status):
                conn = Connection()
                with self.assertRaises(CaptureError):
                    export_recording(io.BytesIO(data), conn, status,
                                     provenance=SYNTHETIC)
                with self.assertRaises(CaptureError):
                    receive(ReadConnection(conn.output.getvalue()), io.BytesIO(),
                            expected_provenance=SYNTHETIC)


if __name__ == '__main__':
    unittest.main()
