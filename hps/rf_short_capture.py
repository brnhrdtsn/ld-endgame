"""Capture a short ADC sample into a new LDRF file via the kernel-owned ring."""
import argparse
import fcntl
import json
import os
import struct
import time
from pathlib import Path

STATUS = struct.Struct("=4Q6I")

def snapshot(fd):
    result = bytearray(STATUS.size)
    fcntl.ioctl(fd, 0x80000000 | STATUS.size << 16 | 0x5262, result)
    return dict(zip(("session","origin","seen","dropped","flags","sequence",
                     "submitted","completed","consumed","failed"), STATUS.unpack(result)))

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output",type=Path)
    parser.add_argument("--duration-ms", type=float, default=0.5,
                        help="target acquisition time in milliseconds (up to 100)")
    args = parser.parse_args()
    if not 0 < args.duration_ms <= 100:
        parser.error("--duration-ms must be greater than zero and at most 100")
    session = time.monotonic_ns()
    with args.output.open("xb") as out:
        fd = os.open("/dev/endgame-rf-capture", os.O_RDONLY | os.O_NONBLOCK)
        try:
            prior = snapshot(fd)
            if prior["flags"] not in (8, 9) or prior["failed"] or not (
                prior["submitted"] == prior["completed"] == prior["consumed"]
            ):
                raise RuntimeError(f"Initial status {prior}")
            fcntl.ioctl(fd,0x40085260,struct.pack("=Q",session))
            try:
                deadline = time.monotonic() + args.duration_ms / 1000
                while time.monotonic() < deadline:
                    try:
                        block = os.read(fd,262144)
                    except BlockingIOError:
                        time.sleep(0.0001)
                        continue
                    if not block:
                        raise RuntimeError("Recorder reached EOF before STOP")
                    out.write(block)
            finally:
                fcntl.ioctl(fd,0x5261)
            deadline = time.monotonic()+3
            while time.monotonic()<deadline:
                try:
                    block = os.read(fd,262144)
                except BlockingIOError:
                    time.sleep(0.001)
                    continue
                if not block:
                    break
                out.write(block)
            else:
                raise TimeoutError(f"RF STOP did not drain: {snapshot(fd)}")
            result = snapshot(fd)
            print(json.dumps(result),flush=True)
            if (result["session"]!=session or result["flags"]!=9 or result["dropped"] or result["failed"] or
                not result["seen"] or result["seen"]%4 or not result["completed"] or
                result["submitted"]!=result["completed"] or result["completed"]!=result["consumed"]):
                raise RuntimeError(f"Incomplete recording {result}")
        finally:
            os.close(fd)

if __name__=="__main__":
    main()
