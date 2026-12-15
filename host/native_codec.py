"""Optional ctypes accelerator; compiled locally by scripts/build_host_native.ps1."""
import ctypes as c
from pathlib import Path
from recording import RecordingError

LIBRARY = Path(__file__).resolve().parent / 'native' / 'rf_convert.dll'


class State(c.Structure):
    _fields_ = [('pending', c.c_uint16 * 4), ('count', c.c_uint32)]


class NativeCodec:
    def __init__(self, encoding):
        self.library = c.CDLL(str(LIBRARY))
        self.function = self.library.rf_convert
        self.function.argtypes = [c.c_char_p, c.c_size_t, c.c_uint, c.c_int,
                                  c.POINTER(State), c.c_void_p, c.c_size_t]
        self.function.restype = c.c_int
        self.state = State()
        self.output = c.create_string_buffer(1032)
        self.signed = encoding == 's16'

    def convert(self, payload, count):
        size = self.function(payload, len(payload), count, self.signed,
                             c.byref(self.state), self.output, len(self.output))
        if size < 0:
            raise RecordingError('invalid sample value/padding or native conversion arguments')
        return self.output.raw[:size]

    def tail(self):
        return tuple(self.state.pending[:self.state.count])

    def reset(self):
        self.state.count = 0
