"""Opt-in UIO backend for a future qualified endgame-rf-replay device binding.

No driver/DT overlay is installed here; the factory image is not compatible.
"""
import ctypes
import fcntl
import mmap
import os
from pathlib import Path
import platform
import re
import sys


class ReplayUIO:
    def __init__(self, device, library):
        if platform.machine() != 'aarch64' or sys.byteorder != 'little':
            raise RuntimeError('physical backend requires little-endian ARM64 Linux')
        if not re.fullmatch(r'/dev/uio[0-9]+', str(device)):
            raise ValueError('expected /dev/uioN, never an arbitrary physical address')
        sysfs = Path('/sys/class/uio')/Path(device).name
        if (sysfs/'name').read_text().strip() != 'endgame-rf-replay':
            raise ValueError('UIO device identity mismatch')
        mapping = sysfs/'maps/map0'
        if (int((mapping/'size').read_text(), 0) != 4096
                or int((mapping/'addr').read_text(), 0) != 0x20020000
                or int((mapping/'offset').read_text(), 0) != 0
                or (mapping/'name').read_text().strip() != 'rfp1-csr'
                or (sysfs/'version').read_text().strip() != '1'):
            raise ValueError('invalid CSR mapping')
        self.library = ctypes.CDLL(str(Path(library).resolve()))
        self.library.rf_read32.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
        self.library.rf_read32.restype = ctypes.c_uint32
        self.library.rf_write32.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32]
        self.library.rf_write32.restype = None
        self.fd = os.open(device, os.O_RDWR | os.O_SYNC | os.O_CLOEXEC)
        try:
            fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.mapping = mmap.mmap(self.fd, 128, flags=mmap.MAP_SHARED,
                                     prot=mmap.PROT_READ | mmap.PROT_WRITE)
            self.pointer = ctypes.addressof(ctypes.c_char.from_buffer(self.mapping))
        except BaseException:
            os.close(self.fd)
            raise

    @staticmethod
    def check(offset):
        if type(offset) is not int or offset % 4 or not 0 <= offset < 128:
            raise ValueError('unaligned/out-of-range CSR')

    def read32(self, offset):
        self.check(offset)
        return self.library.rf_read32(self.pointer, offset)

    def write32(self, offset, value):
        self.check(offset)
        if type(value) is not int or not 0 <= value < 1 << 32:
            raise ValueError('invalid 32-bit value')
        self.library.rf_write32(self.pointer, offset, value)

    def close(self):
        self.mapping.close()
        os.close(self.fd)
        self.pointer = None

    def __enter__(self): return self
    def __exit__(self, *args): self.close()
