"""Bounded live-video bring-up using exclusive RF ownership; no audio session."""
import argparse
import json
import os
from pathlib import Path
import signal
import struct
import time
from hps.audio_playback_owner import publish
from hps.rf_source_owner import adc_lease, priority_waiting

MAGIC = 0xADC10000


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--seconds', type=int, default=20)
    parser.add_argument('--runtime', type=Path, required=True)
    args = parser.parse_args()
    if not 1 <= args.seconds <= 60:
        raise ValueError('duration must be 1..60 seconds')
    stopping = False
    def stop(*_):
        nonlocal stopping
        stopping = True
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    with adc_lease(args.runtime) as acquired:
        if not acquired:
            raise RuntimeError('RF endpoint already owned or a stream is waiting')
        fd = os.open('/dev/endgame-audio-return', os.O_RDWR | os.O_CLOEXEC | os.O_NOFOLLOW)
        capable = False
        def read():
            data = os.pread(fd, 4, 124)
            if len(data) != 4:
                raise RuntimeError('short source CSR read')
            value, = struct.unpack('=I', data)
            if (value & 0xffff0000) != MAGIC:
                raise RuntimeError('qualified ADC source image required')
            return value
        def write(mode):
            if os.pwrite(fd, struct.pack('=I', MAGIC | mode), 124) != 4:
                raise RuntimeError('short source CSR write')
        def wait(mode):
            deadline = time.monotonic() + 1
            while True:
                value = read()
                if mode and (value & 0xc0):
                    raise RuntimeError('ADC source fault')
                # OFF may clear a previous fault; selected/request/settle/invalid
                # must still acknowledge before another source is admitted.
                if not (value & (0x20 if mode else 0xa0)) and (value & 15) == (mode | (mode << 2)):
                    return value
                if time.monotonic() >= deadline:
                    raise TimeoutError('source handshake')
                time.sleep(.001)
        samples = 0
        success = False
        try:
            read(); capable = True
            write(0); wait(0)
            write(1); wait(1)
            publish(args.runtime, source='digital', rf_source='adc', session=None,
                    phase='running', message='Live ADC video test; audio is not started.')
            started = time.monotonic()
            while not stopping and time.monotonic() - started < args.seconds:
                if priority_waiting(args.runtime):
                    break
                value = read()
                if (value & 0xe0) or (value & 15) != 5:
                    raise RuntimeError('ADC mode changed or faulted')
                print(json.dumps(dict(elapsed=time.monotonic()-started, source_csr=value)), flush=True)
                samples += 1
                time.sleep(.25)
            success = True
        finally:
            off_confirmed = False
            try:
                if capable:
                    write(0); wait(0)
                    off_confirmed = True
            finally:
                os.close(fd)  # ADC-aware driver also forces OFF on close.
                publish(args.runtime, source='digital', rf_source='off', session=None,
                        phase='idle' if success and off_confirmed else 'error',
                        message='ADC video test ended; OFF acknowledged.' if off_confirmed else 'ADC video test cleanup requires inspection.')
        print(json.dumps(dict(status='SOURCE_CONTROL_PASS', observations=samples,
                              note='Video lock, pixel validity and ADC rate require separate observations.')), flush=True)


if __name__ == '__main__':
    main()
