"""RAM-only RF upload cost on the board; never opens UIO or writes hardware.

Run from the unpacked runtime with --library ./librf_stream.so. Timing the
upload loop against ordinary RAM isolates CPU cost, not Device-memory latency.
"""
import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import statistics
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--library', required=True)
    args = parser.parse_args()
    lib = ctypes.CDLL(str(Path(args.library).resolve()))
    lib.rf_stream_unpack.argtypes = [ctypes.c_void_p, ctypes.c_size_t,
                                    ctypes.c_void_p, ctypes.c_size_t]
    lib.rf_stream_unpack.restype = ctypes.c_int
    lib.rf_stream_write_lds.argtypes = [ctypes.c_void_p, ctypes.c_void_p,
                                       ctypes.c_void_p, ctypes.c_size_t]
    lib.rf_stream_write_lds.restype = ctypes.c_int
    # Deterministic synthetic LDS bytes, one full bank. Allocation is untimed.
    payload = (bytes(range(256))*10157)[:2600000]
    source = ctypes.create_string_buffer(payload)
    dest = ctypes.create_string_buffer(4160000)
    csr = (ctypes.c_uint32*16)()
    csr[1] = 1
    raw = ctypes.create_string_buffer(32)
    aperture = (ctypes.addressof(raw)+15) & ~15
    original = os.sched_getaffinity(0)
    results = []
    try:
        for cpu in sorted(original):
            os.sched_setaffinity(0, {cpu})
            row = dict(cpu=cpu)
            for name, operation in (
                ('unpack', lambda: lib.rf_stream_unpack(source, len(payload), dest, len(dest))),
                ('upload_loop_to_ram', lambda: lib.rf_stream_write_lds(csr, aperture, source, len(payload))),
                ('sha256', lambda: hashlib.sha256(payload).digest())):
                durations = []
                for _ in range(7):
                    start = time.perf_counter()
                    result = operation()
                    durations.append(time.perf_counter()-start)
                    if isinstance(result, int) and result != 0:
                        raise RuntimeError((name, result))
                row[name+'_median_seconds'] = statistics.median(durations[1:])
            results.append(row)
    finally:
        os.sched_setaffinity(0, original)
    print(json.dumps(dict(scope='RAM only; no FPGA access', bank_samples=2080000,
                          deadline_seconds=0.052, results=results), indent=2))


if __name__ == '__main__':
    main()
