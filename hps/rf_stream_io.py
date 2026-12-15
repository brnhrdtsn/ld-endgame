"""Ordered RFS1 accesses over caller-owned, exclusively mapped UIO regions.

Mapping/provenance checks belong to the future board binding, not this class.
Never use this with the old RFP1 image or an arbitrary /dev/mem mapping.
"""
import ctypes
from pathlib import Path
import platform
import sys


class NativeStreamIO:
    def __init__(self, csr_mapping, payload_mapping, library):
        if platform.machine() != 'aarch64' or sys.byteorder != 'little':
            raise RuntimeError('stream MMIO requires little-endian ARM64 Linux')
        if len(csr_mapping) < 64 or len(payload_mapping) != 4096:
            raise ValueError('invalid RFS1 mapping extents')
        self.csr_mapping, self.payload_mapping = csr_mapping, payload_mapping
        self.csr = ctypes.addressof(ctypes.c_char.from_buffer(csr_mapping))
        self.payload = ctypes.addressof(ctypes.c_char.from_buffer(payload_mapping))
        if self.csr % 4 or self.payload % 16:
            raise ValueError('unaligned RFS1 mappings')
        self.lib = ctypes.CDLL(str(Path(library).resolve()))
        self.lib.rf_read32.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
        self.lib.rf_read32.restype = ctypes.c_uint32
        self.lib.rf_write32.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32]
        self.lib.rf_write32.restype = None
        self.lib.rf_stream_write_lds.argtypes = [ctypes.c_void_p, ctypes.c_void_p,
                                               ctypes.c_void_p, ctypes.c_size_t]
        self.lib.rf_stream_write_lds.restype = ctypes.c_int

    @staticmethod
    def _offset(offset):
        if type(offset) is not int or offset % 4 or not 0 <= offset < 64:
            raise ValueError('invalid RFS1 register offset')

    def read32(self, offset):
        self._offset(offset)
        return self.lib.rf_read32(self.csr, offset)

    def write32(self, offset, value):
        self._offset(offset)
        if type(value) is not int or not 0 <= value < 1 << 32:
            raise ValueError('invalid register value')
        self.lib.rf_write32(self.csr, offset, value)

    def write_lds(self, payload):
        if not isinstance(payload, bytes) or not 0 < len(payload) <= 2_600_000 or len(payload) % 20:
            raise ValueError('expected bounded, complete LDS sample words')
        result = self.lib.rf_stream_write_lds(self.csr, self.payload,
                                             ctypes.c_char_p(payload), len(payload))
        if result != 0:
            raise RuntimeError(f'native RF upload failed ({result}); cold recovery required')
