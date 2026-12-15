"""Experimental Linux ioctl/read backend; kernel owns all DMA mappings.

The wire ABI is shared with hps/linux/endgame_uapi.h (ARM64/x86 ioctl layout).
No userspace physical addresses, mmap, or device reset operations are exposed.
"""
import errno
import os
import struct
import time

from .backend import CaptureError, Completion, Done

MESSAGE = struct.Struct('<6IQ')
INFO, SUBMIT, START, STOP, EVENT, RELEASE, ABORT = (
    (direction << 30) | (size << 16) | (ord('E') << 8) | number
    for number, direction, size in ((0, 2, 32), (1, 1, 32), (2, 1, 32),
                                    (3, 0, 0), (4, 2, 32), (5, 1, 32), (6, 0, 0)))


class _Device:
    def __init__(self, path):
        import fcntl
        self.ioctl = fcntl.ioctl
        self.fd = os.open(path, os.O_RDONLY | os.O_CLOEXEC)

    def command(self, command, fields=(0, 0, 0, 0, 0, 0, 0)):
        if command in (STOP, ABORT):
            self.ioctl(self.fd, command, 0)
            return None
        buffer = bytearray(MESSAGE.pack(*fields))
        self.ioctl(self.fd, command, buffer, True)
        return MESSAGE.unpack(buffer)

    def read(self, size):
        return os.read(self.fd, size)

    def close(self):
        os.close(self.fd)


class LinuxBackend:
    def __init__(self, path='/dev/endgame-dma', *, _device=None):
        self.device = _device if _device is not None else _Device(path)
        self.closed = self.started = self.done = self.aborted = False
        self.held = self.payload = None
        try:
            version, slots, token, words, error, reserved, value = self.device.command(INFO)
            if version != 1 or slots != 8 or words != 131072 or any((token, error, reserved, value)):
                raise CaptureError('unsupported endgame DMA ABI or pool geometry')
            self.slot_count, self.capacity = slots, words * 8
        except BaseException:
            self.device.close()
            self.closed = True
            raise

    def submit(self, slot, token):
        self.device.command(SUBMIT, (0, slot, token, 0, 0, 0, 0))

    def start(self, session_id):
        self.device.command(START, (0, 0, 0, 0, 0, 0, session_id))
        self.started = True

    def stop(self):
        self.device.command(STOP)

    def poll(self, timeout):
        if self.closed or self.aborted or self.done or not self.started:
            raise CaptureError('Linux backend is not running')
        if self.held is not None:
            return self.held
        deadline = time.monotonic() + max(0, timeout)
        while True:
            try:
                kind, slot, token, words, error, reserved, value = self.device.command(EVENT)
                if reserved:
                    raise CaptureError('invalid reserved event field')
                if kind == 1 and slot < self.slot_count and 0 < token <= 0xffffffff and words <= self.capacity // 8 and not value:
                    self.held = Completion(slot, token, words, error)
                    return self.held
                if kind == 2 and not any((slot, token, words, error)) and value < 1 << self.slot_count:
                    self.done = True
                    return Done(tuple(i for i in range(self.slot_count) if value & (1 << i)))
                raise CaptureError('invalid kernel DMA event')
            except OSError as exc:
                if exc.errno != errno.EAGAIN:
                    raise
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return None
            time.sleep(min(remaining, 0.001))

    def data(self, event):
        if event is not self.held or event.error:
            raise CaptureError('invalid DMA data ownership')
        if self.payload is None:
            payload = bytearray(event.words * 8)
            used = 0
            while used < len(payload):
                chunk = self.device.read(len(payload) - used)
                if not chunk or len(chunk) > len(payload) - used:
                    raise CaptureError('short or oversized kernel completion read')
                payload[used:used + len(chunk)] = chunk
                used += len(chunk)
            self.payload = payload
        return memoryview(self.payload).toreadonly()

    def release(self, event):
        if event is not self.held or event.error or (event.words and self.payload is None):
            raise CaptureError('invalid or unread completion release')
        self.device.command(RELEASE, (0, event.slot, event.token, 0, 0, 0, 0))
        self.held = self.payload = None

    def abort(self):
        if not self.closed and not self.done:
            self.aborted = True
            self.device.command(ABORT)

    def close(self):
        if not self.closed:
            try:
                self.abort()
            finally:
                self.device.close()
                self.closed = True

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()
