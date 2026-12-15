"""Check DMA ioctl bounds/exclusive open without submitting any FPGA writes."""
import argparse
import errno
import fcntl
import json
import os
import struct
from hps.rf_stream_dma import StreamDMA, WRITE, BANK_BYTES


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--library', required=True)
    args = parser.parse_args()
    checks = 0
    with StreamDMA('/dev/endgame-rf-dma', args.library) as io:
        before = [io.read32(i) for i in range(0, 48, 4)]
        assert before[0] == 0x52465331 and before[1] & 0x77 == 0 and before[1] & 8
        def rejected(call, expected):
            nonlocal checks
            try: result = call()
            except OSError as error:
                assert error.errno == expected, error
                checks += 1
            else:
                if isinstance(result, int) and expected == errno.EBUSY:
                    os.close(result)
                raise AssertionError('invalid request accepted')
        rejected(lambda: os.open('/dev/endgame-rf-dma', os.O_RDWR), errno.EBUSY)
        rejected(lambda: fcntl.ioctl(io.fd, 0x5209), errno.ENOTTY)
        for offset, value in ((0, 1), (20, 2), (16, 130001), (24, 5), (28, 1)):
            rejected(lambda: fcntl.ioctl(io.fd, WRITE, struct.pack('<II', offset, value)), errno.EINVAL)
        for data in (b'x', bytes(BANK_BYTES+32)):
            rejected(lambda: os.write(io.fd, data), errno.EINVAL)
        assert before == [io.read32(i) for i in range(0, 48, 4)]
    print(json.dumps(dict(status='PASS', rejected_requests=checks, fpga_registers_unchanged=True)))


if __name__ == '__main__': main()
