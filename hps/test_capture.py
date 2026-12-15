import io
import json
from pathlib import Path
import queue
import socket
import struct
import sys
import tempfile
import threading
import tracemalloc
import unittest
import zlib
from dataclasses import replace

from host.recording import HEADER, MAGIC, parse_recording
from .backend import CaptureError, Completion, Done, ReplayBackend
from .capture import capture
from .replay import SessionSource, SocketSink
from .registers import RegisterBackend, DmaBuffer
from .sim_device import CsrReplayDevice
from . import registers as r

ROOT = Path(__file__).resolve().parents[1]


def frame(kind, sid, seq, index, count, payload=b''):
    data = HEADER.pack(MAGIC | kind, sid, seq, index, count, 0)+payload
    return data+struct.pack('<Q', zlib.crc32(data))


def fixture(sid=1, gap=0):
    return (frame(1, sid, 0, gap, 3, struct.pack('<4H', 1, 512, 1023, 0))+
            frame(2, sid, 1, gap+3, gap))


class CaptureTests(unittest.TestCase):
    def test_register_scheduler_mapping_ack_and_cache_handoffs(self):
        class Observed(CsrReplayDevice):
            def __init__(self):
                super().__init__(io.BytesIO(fixture()), 4, 32)
                self.cpu_owned = set()
                self.submits = self.acks = 0
            def sync_for_cpu(self, slot):
                self.cpu_owned.add(slot)
            def sync_for_device(self, slot):
                self.cpu_owned.discard(slot)
            def write32(self, offset, value):
                if offset == r.ACTION and value == r.SUBMIT:
                    self.submits += 1
                    address = self.regs[r.ADDRESS]
                    slot = next(n for n, b in enumerate(self.buffers) if b.address == address)
                    self_test.assertNotIn(slot, self.cpu_owned)
                    self_test.assertIsNone(self.pending)
                    self_test.assertEqual(self.regs[r.WORDS], 4)
                if offset == r.ACTION and value == r.ACK:
                    self.acks += 1
                super().write32(offset, value)
        self_test = self
        device = Observed()
        backend = RegisterBackend(device, device.buffers)
        output = io.BytesIO()
        result = capture(backend, output.write, 1)
        self.assertEqual(output.getvalue(), fixture())
        self.assertEqual(device.acks, result.buffers)
        self.assertGreaterEqual(device.submits, device.acks)
        self.assertEqual(backend.states, ['free']*4)
        self.assertEqual(device.read32(r.STATUS), r.CAN_START)
        self.assertEqual((device.regs[r.SID_LO], device.regs[r.SID_HI]), (1, 0))

    def test_register_fault_and_timeout_never_reset_or_free_dma(self):
        for hold in (False, True):
            device = CsrReplayDevice(io.BytesIO(fixture()), 3, 64)
            device.error, device.hold = 2, hold
            backend = RegisterBackend(device, device.buffers)
            ticks = iter(i/100 for i in range(1000))
            with self.assertRaises(CaptureError):
                capture(backend, lambda _: None, 1, timeout=.3, clock=lambda: next(ticks))
            self.assertTrue(device.stopped)
            self.assertTrue(backend.aborted)
            self.assertTrue(all(s == 'quarantined' for s in backend.states))
            if not hold:
                self.assertIsNotNone(device.completion)
                self.assertTrue(device.fault)

    def test_reject_bad_dma_pool_before_register_access(self):
        pools = ([DmaBuffer(1, 32), DmaBuffer(64, 32)],
                 [DmaBuffer(0x100000000, 32), DmaBuffer(64, 32)],
                 [DmaBuffer(0, 64), DmaBuffer(32, 64)],
                 [DmaBuffer(0, 32), DmaBuffer(64, 64)])
        for pool in pools:
            with self.assertRaises(ValueError):
                RegisterBackend(None, pool)

    def test_all_buffer_boundaries_loss_and_exact_replay(self):
        for capacity in range(32, 320, 32):
            for gap in (0, 17):
                with self.subTest(capacity=capacity, gap=gap):
                    blob = fixture(gap=gap)
                    backend = ReplayBackend(io.BytesIO(blob), 3, capacity)
                    output = io.BytesIO()
                    result = capture(backend, output.write, 1)
                    self.assertEqual(output.getvalue(), blob)
                    self.assertEqual((result.samples, result.dropped), (3, gap))
                    self.assertEqual(backend.states, ['free']*3)
                    self.assertTrue(backend.done)

    def test_end_is_not_sent_before_confirmed_done(self):
        blob = fixture()
        output = io.BytesIO()
        class Observed(ReplayBackend):
            def release(self, event):
                self_test.assertNotIn(blob[-56:], output.getvalue())
                return super().release(event)
            def poll(self, timeout):
                event = super().poll(timeout)
                if isinstance(event, Done):
                    self_test.assertNotIn(blob[-56:], output.getvalue())
                return event
        self_test = self
        capture(Observed(io.BytesIO(blob), 3, 32), output.write, 1)
        self.assertEqual(output.getvalue(), blob)

    def test_completion_metadata_errors_quarantine_without_end(self):
        mutations = (
            lambda e: replace(e, slot=99), lambda e: replace(e, token=e.token+1),
            lambda e: replace(e, error=2), lambda e: replace(e, words=99999),
            lambda e: replace(e, words=0),
        )
        for mutate in mutations:
            class Broken(ReplayBackend):
                def poll(self, timeout):
                    return mutate(super().poll(timeout))
            backend = Broken(io.BytesIO(fixture()), 3, 64)
            output = io.BytesIO()
            with self.assertRaises(CaptureError):
                capture(backend, output.write, 1)
            self.assertTrue(backend.aborted)
            self.assertTrue(all(s == 'quarantined' for s in backend.states))
            self.assertNotIn(fixture()[-56:], output.getvalue())

    def test_corrupt_truncated_wrong_session_sequence_and_extra_data(self):
        corrupt = bytearray(fixture()); corrupt[48] ^= 1
        cases = [bytes(corrupt), fixture()[:-8], fixture(sid=2), fixture()+fixture(),
                 frame(1, 1, 2, 0, 3, struct.pack('<4H', 1, 2, 3, 0)),
                 fixture()[:-56]+frame(2, 1, 1, 3, 1)]
        for blob in cases:
            backend = ReplayBackend(io.BytesIO(blob), 2, 32)
            with self.assertRaises(CaptureError):
                capture(backend, lambda _: None, 1)
            self.assertTrue(backend.aborted)

    def test_sink_failure_does_not_release_held_dma_buffer(self):
        backend = ReplayBackend(io.BytesIO(fixture()), 2, 64)
        def failed(_):
            raise OSError('disconnected')
        with self.assertRaisesRegex(OSError, 'disconnected'):
            capture(backend, failed, 1)
        self.assertIsNotNone(backend.held)
        self.assertTrue(backend.aborted)
        self.assertTrue(all(s == 'quarantined' for s in backend.states))

    def test_stall_timeout_and_stop_drain(self):
        class Quiet(ReplayBackend):
            def poll(self, timeout):
                return None
        backend = Quiet(io.BytesIO(fixture()), 2, 64)
        ticks = iter(i/10 for i in range(100))
        with self.assertRaisesRegex(CaptureError, 'timeout'):
            capture(backend, lambda _: None, 1, timeout=0.3, clock=lambda: next(ticks))
        self.assertTrue(backend.aborted)
        backend = ReplayBackend(io.BytesIO(fixture()), 2, 64)
        output = io.BytesIO()
        capture(backend, output.write, 1, stop_requested=lambda: True)
        self.assertTrue(backend.stop_requested)
        self.assertEqual(output.getvalue(), fixture())

    def test_done_requires_return_of_all_unused_slots(self):
        class MissingCancellation(ReplayBackend):
            def poll(self, timeout):
                event = super().poll(timeout)
                return Done(()) if isinstance(event, Done) else event
        backend = MissingCancellation(io.BytesIO(fixture()), 4, 64)
        with self.assertRaisesRegex(CaptureError, 'outstanding buffer'):
            capture(backend, lambda _: None, 1)

    def test_replay_buffer_ownership_and_short_reads(self):
        class Fragmented(io.BytesIO):
            def read(self, size):
                return super().read(min(size, 3))
        backend = ReplayBackend(Fragmented(fixture()), 2, 64)
        backend.submit(0, 1)
        with self.assertRaises(CaptureError):
            backend.submit(0, 2)
        backend.start(1)
        event = backend.poll(0.1)
        self.assertEqual(bytes(backend.data(event)), fixture()[:64])
        self.assertTrue(backend.data(event).readonly)
        backend.release(event)
        with self.assertRaises(CaptureError):
            backend.data(event)
        with self.assertRaises(CaptureError):
            backend.release(event)

    def test_large_finite_stream_has_bounded_memory(self):
        class Generated:
            def __init__(self):
                self.sequence = 0
                self.pending = b''
            def read(self, size):
                if not self.pending:
                    seq = self.sequence
                    if seq > 4000:
                        return b''
                    self.pending = (frame(1, 1, seq, seq*512, 512, b'\0'*1024)
                                    if seq < 4000 else frame(2, 1, seq, seq*512, 0))
                    self.sequence += 1
                result, self.pending = self.pending[:size], self.pending[size:]
                return result
        tracemalloc.start()
        try:
            result = capture(ReplayBackend(Generated(), 4, 65536), lambda _: None, 1)
            _, peak = tracemalloc.get_traced_memory()
        finally:
            tracemalloc.stop()
        self.assertEqual(result.samples, 4000*512)
        self.assertLess(peak, 1024*1024)

    def test_session_selection_and_missing_id(self):
        source = SessionSource(io.BytesIO(fixture(9)+fixture(12)), 12)
        output = io.BytesIO()
        capture(ReplayBackend(source, 2, 32), output.write, 12)
        self.assertEqual(output.getvalue(), fixture(12))
        source = SessionSource(io.BytesIO(fixture(9)), 12)
        with self.assertRaises(CaptureError):
            source.read(64)

    def test_actual_rtl_hps_fixture(self):
        path = ROOT/'sim/hps_dma/hps_dma_capture.bin'
        if not path.exists():
            self.skipTest('run scripts/check_hps_dma.ps1 to generate the RTL fixture')
        sessions = parse_recording(path.read_bytes())
        for session in sessions:
            with path.open('rb') as file:
                device = CsrReplayDevice(SessionSource(file, session.session_id), 4, 128)
                backend = RegisterBackend(device, device.buffers)
                output = io.BytesIO()
                capture(backend, output.write, session.session_id)
            self.assertEqual(parse_recording(output.getvalue()), [session])

    def test_tcp_to_existing_pc_receiver(self):
        # The PC modules also remain runnable as standalone scripts.
        sys.path.insert(0, str(ROOT/'host'))
        from tcp_recording import receive
        outcome = queue.Queue(maxsize=1)
        with tempfile.TemporaryDirectory() as directory, socket.socket() as listener:
            listener.bind(('127.0.0.1', 0)); listener.listen(1); listener.settimeout(3)
            def receiver():
                try:
                    connection, _ = listener.accept()
                    with connection:
                        outcome.put(receive(connection, directory, 's16', 'python', 2))
                except Exception as error:
                    outcome.put(error)
            worker = threading.Thread(target=receiver)
            worker.start()
            try:
                with socket.create_connection(listener.getsockname(), timeout=2) as connection:
                    sink = SocketSink(connection, 31)
                    device = CsrReplayDevice(io.BytesIO(fixture(gap=17)), 3, 32)
                    capture(RegisterBackend(device, device.buffers), sink.send, 1)
                    sink.finish()
            finally:
                worker.join(5)
            self.assertFalse(worker.is_alive())
            self.assertEqual(outcome.get_nowait(), 1)
            completed = Path(directory)/'session_1.lossy'
            metadata = json.loads((completed/'metadata.json').read_text())
            self.assertEqual(metadata['total_dropped'], 17)
            self.assertEqual((completed/'capture.s16').read_bytes(), struct.pack('<3h', -32704, 0, 32704))


if __name__ == '__main__':
    unittest.main()
