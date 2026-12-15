import io
import json
from pathlib import Path
import queue
import socket
import struct
import sys
import tempfile
import threading
import unittest

from .backend import ReplayBackend, CaptureError
from .capture import capture
from .replay import SessionSource, SocketSink
from .registers import RegisterBackend
from .sim_device import CsrReplayDevice
from .test_capture import frame
from host.verify_synthetic import verify

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT/'host'))
from stream_recording import record
from tcp_recording import receive
from recording import RecordingError


def ramp(sid=901, phase=937, gap=0, trailing=0):
    count = 4097
    parts = []
    for seq, start in enumerate(range(0, count, 512)):
        size = min(512, count-start)
        values = [(phase+gap+start+i) % 1024 for i in range(size)]
        values += [0]*(-size % 4)
        parts.append(frame(1, sid, seq, gap+start, size,
                           struct.pack('<'+'H'*len(values), *values)))
    parts.append(frame(2, sid, len(parts), count+gap+trailing, gap+trailing))
    return b''.join(parts)


class BringupTests(unittest.TestCase):
    def test_timed_stop_starts_after_backend_start_and_drains_once(self):
        now = [0.0]
        class Timed(ReplayBackend):
            stops = 0
            def start(self, sid):
                now[0] += 100  # Slow initialization must not consume duration.
                super().start(sid)
            def stop(self):
                self.stops += 1
                super().stop()
            def poll(self, timeout):
                now[0] += timeout
                if not self.stop_requested:
                    return None
                return super().poll(timeout)
        backend = Timed(io.BytesIO(ramp()), 3, 4096)
        output = io.BytesIO()
        result = capture(backend, output.write, 901, duration=.35, timeout=5,
                         clock=lambda: now[0])
        self.assertEqual(backend.stops, 1)
        self.assertGreaterEqual(now[0], 100.35)
        self.assertLess(now[0], 102)
        self.assertEqual(result.samples, 4097)
        self.assertEqual(output.getvalue(), ramp())

    def test_invalid_duration_has_no_dma_side_effects(self):
        for duration in (0, -1, float('inf'), float('nan')):
            backend = ReplayBackend(io.BytesIO(ramp()), 3, 64)
            with self.assertRaises(ValueError):
                capture(backend, lambda _: None, 901, duration=duration)
            self.assertEqual(backend.states, ['free']*3)

    def test_timed_stop_without_completion_quarantines_and_never_sends_end(self):
        now = [0.0]
        class Stalled(ReplayBackend):
            def poll(self, timeout):
                now[0] += timeout
                return None
        backend = Stalled(io.BytesIO(ramp()), 3, 64)
        output = io.BytesIO()
        with self.assertRaisesRegex(CaptureError, 'timeout'):
            capture(backend, output.write, 901, duration=.2, timeout=.5,
                    clock=lambda: now[0])
        self.assertTrue(backend.stop_requested)
        self.assertTrue(backend.aborted)
        self.assertEqual(output.getvalue(), b'')
        self.assertEqual(backend.states, ['quarantined']*3)

    def test_tcp_capture_to_persisted_ramp_both_formats(self):
        # Models DMA/CSR, exercises real loopback TCP and production PC receiver.
        for encoding in ('lds', 's16'):
            with tempfile.TemporaryDirectory() as directory, socket.socket() as listener:
                listener.bind(('127.0.0.1', 0))
                listener.listen(1)
                listener.settimeout(5)
                errors = queue.Queue()
                def receiver():
                    try:
                        connection, _ = listener.accept()
                        with connection:
                            receive(connection, directory, encoding, 'python', 5)
                    except BaseException as error:
                        errors.put(error)
                thread = threading.Thread(target=receiver)
                thread.start()
                try:
                    device = CsrReplayDevice(io.BytesIO(ramp()), 4, 256)
                    backend = RegisterBackend(device, device.buffers)
                    with socket.create_connection(listener.getsockname(), timeout=5) as connection:
                        sink = SocketSink(connection, 257)  # Split headers and payloads.
                        capture(backend, sink.send, 901)
                        sink.finish()
                finally:
                    thread.join(10)
                self.assertFalse(thread.is_alive())
                if not errors.empty():
                    raise errors.get()
                result = verify(Path(directory)/'session_901.complete', expected_phase=937)
                self.assertEqual((result['samples'], result['dropped']), (4097, 0))

    def test_rtl_dma_replay_ramp_and_reported_losses(self):
        fixture = ROOT/'sim/hps_dma/hps_dma_capture.bin'
        if not fixture.is_file():
            self.skipTest('run scripts/check_hps_dma.ps1 to generate RTL fixture')
        for sid in (401, 402, 403, 404):
            for encoding in ('lds', 's16'):
                with tempfile.TemporaryDirectory() as directory, fixture.open('rb') as file:
                    device = CsrReplayDevice(SessionSource(file, sid), 4, 256)
                    backend = RegisterBackend(device, device.buffers)
                    output = io.BytesIO()
                    result = capture(backend, output.write, sid)
                    record(io.BytesIO(output.getvalue()), directory, encoding, 'python')
                    suffix = 'lossy' if result.dropped else 'complete'
                    checked = verify(Path(directory)/f'session_{sid}.{suffix}', expected_phase=0)
                    self.assertEqual(checked['samples'], result.samples)
                    self.assertEqual(checked['dropped'], result.dropped)

    def test_gaps_tail_phase_and_corrupted_artifacts(self):
        for encoding in ('lds', 's16'):
            with tempfile.TemporaryDirectory() as directory:
                record(io.BytesIO(ramp(gap=17, trailing=11)), directory, encoding, 'python')
                path = Path(directory)/'session_901.lossy'
                checked = verify(path)
                self.assertEqual((checked['phase'], checked['dropped']), (937, 28))
                with self.assertRaisesRegex(ValueError, 'ramp mismatch'):
                    verify(path, expected_phase=938)
                raw = path/f'capture.{encoding}'
                original = raw.read_bytes()
                raw.write_bytes(original[:10]+bytes([original[10] ^ 0x40])+original[11:])
                with self.assertRaises(ValueError):
                    verify(path)
                raw.write_bytes(original[:-1])
                with self.assertRaises(ValueError):
                    verify(path)
                raw.write_bytes(original)
                gaps = path/'gaps.jsonl'
                saved = gaps.read_bytes()
                gaps.write_text('{"start":0,"count":18}\n')
                with self.assertRaises(ValueError):
                    verify(path)
                gaps.write_bytes(saved)
                meta = path/'metadata.json'
                data = json.loads(meta.read_text())
                data['file_samples'] += 1
                meta.write_text(json.dumps(data))
                with self.assertRaises(ValueError):
                    verify(path)

    def test_crc_failure_does_not_commit(self):
        damaged = bytearray(ramp())
        damaged[55] ^= 1
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaisesRegex(RecordingError, 'CRC'):
                record(io.BytesIO(damaged), directory, 'lds', 'python')
            self.assertFalse(list(Path(directory).glob('*.complete')))


if __name__ == '__main__':
    unittest.main()
