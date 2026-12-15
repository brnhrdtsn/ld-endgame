"""Bounded RFS1 DMA IO; kernel owns all DMA addresses and FPGA mappings."""
import ctypes
import fcntl
import os
from pathlib import Path
import platform
import stat
import struct
import sys

READ = 0xc0085200
WRITE = 0x40085201
BANK_BYTES = 4160000


class StreamDMA:
    def __init__(self, device, library):
        if platform.machine() != 'aarch64' or sys.byteorder != 'little':
            raise RuntimeError('RFS1 DMA requires little-endian ARM64')
        if device != '/dev/endgame-rf-dma':
            raise ValueError('expected /dev/endgame-rf-dma')
        self.lib = ctypes.CDLL(str(Path(library).resolve()))
        self.lib.rf_stream_unpack.argtypes = [ctypes.c_void_p, ctypes.c_size_t,
                                             ctypes.c_void_p, ctypes.c_size_t]
        self.lib.rf_stream_unpack.restype = ctypes.c_int
        self.buffer = ctypes.create_string_buffer(BANK_BYTES)
        expected = tuple(map(int, Path('/sys/class/misc/endgame-rf-dma/dev').read_text().strip().split(':')))
        self.fd = os.open(device, os.O_RDWR | os.O_CLOEXEC | os.O_NOFOLLOW)
        try:
            info = os.fstat(self.fd)
            if not stat.S_ISCHR(info.st_mode) or (os.major(info.st_rdev), os.minor(info.st_rdev)) != expected:
                raise ValueError('DMA device identity mismatch')
        except BaseException:
            self.close()
            raise

    def read32(self, offset):
        if type(offset) is not int or offset < 0 or offset > 56 or offset % 4:
            raise ValueError('invalid CSR offset')
        data = bytearray(struct.pack('<II', offset, 0))
        fcntl.ioctl(self.fd, READ, data, True)
        return struct.unpack('<II', data)[1]

    def write32(self, offset, value):
        if (type(offset) is not int or offset not in (8, 12, 16, 20, 24, 56)
                or type(value) is not int or not 0 <= value <= 0xffffffff):
            raise ValueError('invalid CSR write')
        fcntl.ioctl(self.fd, WRITE, struct.pack('<II', offset, value))

    def enable_packed(self):
        if self.read32(52) != 0x4c445031:
            raise RuntimeError('FPGA lacks LDP1 packed RF capability')
        status = self.read32(4)
        if status & 0x177 or not status & 8:
            raise RuntimeError('packed mode requires a fresh unused epoch')
        self.write32(56, 1)
        if self.read32(56) != 1 or self.read32(4) & 6:
            raise RuntimeError('packed RF mode was not acknowledged')
        self.packed = True

    def write_lds(self, payload):
        if not isinstance(payload, bytes) or not 0 < len(payload) <= 2600000 or len(payload) % 20:
            raise ValueError('expected bounded complete LDS words')
        if getattr(self, 'packed', False):
            raw = payload + bytes((-len(payload)) % 16)
            if os.write(self.fd, raw) != len(raw):
                raise RuntimeError('short packed DMA upload; do not retry epoch')
            return
        size = len(payload)//5*8
        if self.lib.rf_stream_unpack(ctypes.c_char_p(payload), len(payload), self.buffer, BANK_BYTES):
            raise RuntimeError('LDS unpack failed')
        written = os.write(self.fd, memoryview(self.buffer).cast('B')[:size])
        if written != size:
            raise RuntimeError('short DMA upload; do not retry epoch')

    def close(self):
        os.close(self.fd)

    def __enter__(self): return self
    def __exit__(self, *args): self.close()
