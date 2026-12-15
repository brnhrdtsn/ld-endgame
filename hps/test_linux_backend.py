"""Ioctl boundary simulation. Does not load a kernel or emulate DMA coherency."""
import errno
import io
from pathlib import Path
import unittest

from .backend import CaptureError, Completion, Done
from .capture import capture
from .linux_backend import LinuxBackend, INFO, SUBMIT, START, STOP, EVENT, RELEASE, ABORT
from .registers import RegisterBackend
from .sim_device import CsrReplayDevice
from .test_capture import fixture
from .replay import SessionSource


class IoctlModel:
    def __init__(self, raw):
        self.io = CsrReplayDevice(io.BytesIO(raw), 8, 1048576)
        self.backend = RegisterBackend(self.io, self.io.buffers)
        self.held = None
        self.offset = 0
        self.closed = self.aborted = False
        self.bad_read = False
        self.read_calls = 0

    def command(self, command, fields=(0, 0, 0, 0, 0, 0, 0)):
        _, slot, token, _, _, _, value = fields
        if command == INFO:
            return (1, 8, 0, 131072, 0, 0, 0)
        if command == SUBMIT:
            return self.backend.submit(slot, token)
        if command == START:
            return self.backend.start(value)
        if command == STOP:
            return self.backend.stop()
        if command == ABORT:
            self.aborted = True
            return self.backend.abort()
        if command == RELEASE:
            if self.held is None or (slot, token) != (self.held.slot, self.held.token) or self.offset != self.held.words * 8:
                raise OSError(errno.EINVAL, 'unread or stale completion')
            self.backend.release(self.held)
            self.held = None
            self.offset = 0
            return None
        if command == EVENT:
            event = self.backend.poll(0)
            if event is None:
                raise BlockingIOError(errno.EAGAIN, 'not ready')
            if isinstance(event, Completion):
                self.held = event
                return (1, event.slot, event.token, event.words, event.error, 0, 0)
            return (2, 0, 0, 0, 0, 0, sum(1 << i for i in event.cancelled))
        raise AssertionError(command)

    def read(self, size):
        self.read_calls += 1
        if self.bad_read:
            return b''
        data = self.backend.data(self.held)[self.offset:self.offset + min(size, 37)]
        self.offset += len(data)
        return bytes(data)

    def close(self):
        self.closed = True


class LinuxBackendTests(unittest.TestCase):
    def test_capture_byte_exact_fragmented_reads_and_done(self):
        device = IoctlModel(fixture(gap=2))
        out = io.BytesIO()
        with LinuxBackend(_device=device) as backend:
            result = capture(backend, out.write, 1)
        self.assertEqual(out.getvalue(), fixture(gap=2))
        self.assertEqual((result.samples, result.dropped), (3, 2))
        self.assertTrue(device.closed)
        self.assertFalse(device.aborted)
        self.assertGreater(device.read_calls, 1)

    def test_readonly_copy_and_release_ownership(self):
        device = IoctlModel(fixture())
        with LinuxBackend(_device=device) as backend:
            backend.submit(0, 1)
            backend.start(1)
            event = backend.poll(.1)
            self.assertIs(event, backend.poll(0))
            with self.assertRaises(CaptureError):
                backend.release(event)
            data = backend.data(event)
            self.assertTrue(data.readonly)
            calls = device.read_calls
            self.assertEqual(backend.data(event), data)
            self.assertEqual(device.read_calls, calls)
            backend.release(event)
            with self.assertRaises(CaptureError):
                backend.release(event)
            self.assertIsInstance(backend.poll(.1), Done)
        self.assertEqual(bytes(data), fixture())  # Copied view survives kernel reuse.

    def test_read_failure_and_close_quarantine(self):
        device = IoctlModel(fixture())
        device.bad_read = True
        with LinuxBackend(_device=device) as backend:
            with self.assertRaisesRegex(CaptureError, 'kernel completion read'):
                capture(backend, lambda _: None, 1)
        self.assertTrue(device.aborted and device.closed)
        self.assertIn('quarantined', device.backend.states)
        self.assertIsNotNone(device.held)

    def test_error_completion_cannot_be_read_or_released(self):
        device = IoctlModel(fixture())
        device.io.error = 2
        with LinuxBackend(_device=device) as backend:
            backend.submit(0, 1)
            backend.start(1)
            event = backend.poll(.1)
            self.assertEqual(event.error, 2)
            for operation in (backend.data, backend.release):
                with self.assertRaises(CaptureError):
                    operation(event)
        self.assertTrue(device.aborted)

    def test_eagain_is_bounded_and_other_errors_propagate(self):
        device = IoctlModel(fixture())
        device.io.hold = True
        with LinuxBackend(_device=device) as backend:
            backend.submit(0, 1)
            backend.start(1)
            self.assertIsNone(backend.poll(0))
            original = device.command
            def failed(command, fields=(0,) * 7):
                if command == EVENT:
                    raise OSError(errno.EIO, 'hardware fault')
                return original(command, fields)
            device.command = failed
            with self.assertRaises(OSError):
                backend.poll(0)

    def test_unknown_abi_closes_without_start(self):
        device = IoctlModel(fixture())
        device.command = lambda *_: (99, 8, 0, 131072, 0, 0, 0)
        with self.assertRaisesRegex(CaptureError, 'unsupported'):
            LinuxBackend(_device=device)
        self.assertTrue(device.closed)
        self.assertFalse(device.backend.started)

    def test_malformed_events_rejected(self):
        invalid = ((3, 0, 0, 0, 0, 0, 0), (1, 8, 1, 1, 0, 0, 0),
                   (1, 0, 1, 131073, 0, 0, 0), (1, 0, 1, 1, 0, 1, 0),
                   (2, 0, 0, 0, 0, 0, 256), (2, 1, 0, 0, 0, 0, 0))
        for event in invalid:
            with self.subTest(event=event):
                device = IoctlModel(fixture())
                with LinuxBackend(_device=device) as backend:
                    backend.submit(0, 1)
                    backend.start(1)
                    original = device.command
                    device.command = lambda cmd, fields=(0,) * 7: event if cmd == EVENT else original(cmd, fields)
                    with self.assertRaises(CaptureError):
                        backend.poll(0)

    def test_all_generated_hps_rtl_sessions(self):
        path = Path(__file__).resolve().parents[1] / 'sim/hps_dma/hps_dma_capture.bin'
        if not path.exists():
            self.skipTest('run scripts/check_hps_dma.ps1 to generate RTL fixture')
        for sid in (401, 402, 403, 404, 405, 406, 409):
            with self.subTest(sid=sid), path.open('rb') as source:
                raw = SessionSource(source, sid).read(1000000)
                output = io.BytesIO()
                with LinuxBackend(_device=IoctlModel(raw)) as backend:
                    capture(backend, output.write, sid)
                self.assertEqual(output.getvalue(), raw)


if __name__ == '__main__':
    unittest.main()
