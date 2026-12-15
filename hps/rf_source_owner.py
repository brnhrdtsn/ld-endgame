"""Exclusive RF ownership: an explicit replay request preempts idle ADC capture.

All participants use the existing playback lock. Priority is separate so a
waiting replay can request ADC shutdown without touching the running hardware.
"""
from contextlib import contextmanager
import os
from pathlib import Path
import struct
import time


def priority_path(runtime):
    return Path(runtime).with_suffix('.rf-priority.lock')


def priority_waiting(runtime):
    import fcntl
    with priority_path(runtime).open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
        return False


@contextmanager
def stream_lease(runtime, timeout=20):
    import fcntl
    runtime = Path(runtime)
    runtime.parent.mkdir(parents=True, exist_ok=True)
    with priority_path(runtime).open('a') as priority, runtime.with_suffix('.lock').open('a') as owner:
        # A second stream request must not queue invisibly behind the first.
        fcntl.flock(priority, fcntl.LOCK_EX | fcntl.LOCK_NB)
        deadline = time.monotonic() + timeout
        while True:
            try:
                fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise TimeoutError('RF owner did not release after replay request')
                time.sleep(.05)
        yield


@contextmanager
def adc_lease(runtime):
    import fcntl
    runtime = Path(runtime)
    runtime.parent.mkdir(parents=True, exist_ok=True)
    with runtime.with_suffix('.lock').open('a') as owner:
        acquired = False
        if not priority_waiting(runtime):
            try:
                fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
                if priority_waiting(runtime):
                    fcntl.flock(owner, fcntl.LOCK_UN)
                else:
                    acquired = True
            except BlockingIOError:
                pass
        yield acquired


def next_session(runtime, device='/dev/endgame-analog-dma'):
    """Call only while holding playback.lock, after the previous child exits.

    STATUS is the existing32-byte ioctl ABI. Opening/closing the DMA device
    invokes its stop-on-close policy, so this is never a concurrent monitor.
    """
    import fcntl
    fd = os.open(device, os.O_RDWR | os.O_CLOEXEC | os.O_NOFOLLOW)
    try:
        buf = bytearray(32)
        fcntl.ioctl(fd, 0x80204143, buf, True)
        status, _, _, _, _, _, session = struct.unpack('=6IQ', buf)
        if not status & 4 or status & 256:
            raise RuntimeError('ADC/replay handoff requires a quiescent DMA endpoint')
    finally:
        os.close(fd)
    counter = Path(runtime).with_suffix('.session')
    previous = int(counter.read_text()) if counter.exists() else 0
    chosen = max(previous, session) + 1
    if chosen >= 2**64:
        raise OverflowError('RF session exhausted')
    temporary = counter.with_suffix('.session.tmp')
    temporary.write_text(str(chosen) + '\n')
    os.replace(temporary, counter)
    return chosen
