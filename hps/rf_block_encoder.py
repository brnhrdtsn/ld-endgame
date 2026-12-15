"""Bounded LDRF-to-EGRC converter for the timed board sender."""
import ctypes as c
from pathlib import Path

from rf_capture_wire import DATA, END, HARDWARE, START, Frame, encode


class State(c.Structure):
    _fields_ = [(name, c.c_uint64) for name in ("session", "sequence", "samples", "group")] + [
        ("in_group", c.c_uint32), ("ended", c.c_uint32), ("tail_size", c.c_uint32),
        ("tail", c.c_ubyte * 1080)]


class PackedStream:
    def __init__(self, library=None):
        self.lib = c.CDLL(str(library or Path(__file__).with_name("rf_live_pack.so")))
        self.convert = self.lib.rf_pack_slot
        self.convert.argtypes = [c.POINTER(State), c.c_void_p, c.c_size_t, c.c_void_p,
                                 c.c_size_t, c.POINTER(c.c_size_t)]
        self.convert.restype = c.c_int
        self.state = State()
        self.checksum = self.lib.rf_crc32
        self.checksum.argtypes = [c.c_char_p, c.c_size_t]
        self.checksum.restype = c.c_uint32
        self.output = c.create_string_buffer(170000)
        self.sent = self.sequence = 0

    def frame(self, kind, payload=b""):
        samples = len(payload) // 5 * 4
        blob = encode(Frame(kind, HARDWARE, self.state.session, self.sequence,
                            self.origin + self.sent, 40_000_000, samples, payload),
                      payload_crc32=lambda data: self.checksum(data, len(data)))
        self.sequence += 1
        self.sent += samples
        return blob

    def start(self, session, origin):
        self.state.session = session
        self.origin = origin
        return self.frame(START)

    def feed(self, slot):
        view = memoryview(slot)
        data = bytes(view) if view.readonly else (c.c_char * len(view)).from_buffer(view)
        written = c.c_size_t()
        rc = self.convert(c.byref(self.state), data, len(view), self.output,
                          len(self.output), c.byref(written))
        if rc:
            raise ValueError(f"LDRF record {self.state.sequence} rejected ({rc})")
        return self.frame(DATA, self.output[:written.value]) if written.value else b""

    def finish(self, status):
        if (self.state.tail_size or not self.state.ended or self.state.in_group
                or self.state.samples != self.sent or status["seen"] != self.sent
                or self.state.session != status["session"] or self.origin != status["origin"]
                or status["flags"] != 9 or status["failed"] or status["dropped"]):
            raise ValueError("LDRF END and source status disagree")
        return self.frame(END)
