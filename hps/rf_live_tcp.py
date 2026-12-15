"""Send a timed stream of kernel-completed LDRF records to the controlling SSH peer."""
import argparse
from collections import deque
import fcntl
import json
import os
import queue
import select
import socket
import struct
import sys
import threading
import time

from rf_short_capture import snapshot

SLOT_BYTES = 262144
# Full-side TCP capture handles about 84 MB/s of DMA records before packing.
# 512 slots cover about 1.6 s while the peer or network temporarily stalls.
CONTINUOUS_TCP_SLOTS = 512


def stream(connection, fd, seconds, sender_cpu=None, packed=False, diagnostic_log=None,
           *, encoder=None, stop_event=None, finish_transport=None, slots=32):
    prior = snapshot(fd)
    if (prior["flags"] not in (8, 9) or prior["failed"]
            or not prior["submitted"] == prior["completed"] == prior["consumed"]):
        raise RuntimeError(f"Recorder unavailable: {prior}")
    pending = queue.Queue()
    free = queue.LifoQueue()
    for _ in range(slots):
        buf = bytearray(SLOT_BYTES)
        # Fault in destination pages before the driver holds its service mutex.
        for page in range(0, SLOT_BYTES, 4096):
            buf[page] = 1
        free.put(buf)
    discard = bytearray(SLOT_BYTES)
    finished = threading.Event()
    errors = []
    sent_bytes = 0
    if packed:
        from rf_block_encoder import PackedStream
        encoder = PackedStream()
    start = None
    reads = deque(maxlen=128)
    sends = deque(maxlen=128)
    rejected = None
    read_slots = 0
    sent_slots = 0
    sent_input_bytes = 0
    peak_pending = 0

    if diagnostic_log:
        from rf_gap_diagnostics import rejected_record

    def transmit():
        nonlocal sent_bytes, sent_slots, sent_input_bytes, rejected
        try:
            if sender_cpu is not None:
                os.sched_setaffinity(0, {sender_cpu})
            while not errors and (not finished.is_set() or not pending.empty()):
                try:
                    buf, size = pending.get(timeout=0.02)
                except queue.Empty:
                    continue
                data = memoryview(buf)[:size]
                if encoder:
                    if not encoder.sequence:
                        header = encoder.start(start["session"], start["origin"])
                        connection.sendall(header)
                        sent_bytes += len(header)
                    prefix_length = encoder.state.tail_size
                    try:
                        data = encoder.feed(data)
                    except ValueError:
                        if diagnostic_log:
                            rejected = rejected_record(encoder, data, prefix_length,
                                                       sent_input_bytes, SLOT_BYTES)
                        raise
                if data:
                    connection.sendall(data)
                    sent_bytes += len(data)
                if diagnostic_log:
                    sent_slots += 1
                    sent_input_bytes += size
                    sends.append((sent_slots, time.monotonic_ns()))
                free.put(buf)
        except Exception as error:
            errors.append(error)

    def read_slot():
        nonlocal read_slots, peak_pending
        try:
            buf = free.get_nowait()
        except queue.Empty:
            buf = discard
        try:
            size = os.readv(fd, (buf,))
        except BlockingIOError:
            if buf is not discard:
                free.put(buf)
            time.sleep(0.0001)
            return None
        if size and buf is discard and not errors:
            errors.append(RuntimeError("Network queue full"))
        if size and not errors:
            if diagnostic_log:
                read_slots += 1
                queued = pending.qsize()
                peak_pending = max(peak_pending, queued)
                reads.append((read_slots, time.monotonic_ns(), queued))
            pending.put((buf, size))
        elif buf is not discard:
            free.put(buf)
        return size

    sender = threading.Thread(target=transmit)
    sender.start()
    session = max(time.monotonic_ns(), prior["session"] + 1)
    try:
        fcntl.ioctl(fd, 0x40085260, struct.pack("=Q", session))
        try:
            if encoder:
                start = snapshot(fd)
                if start["session"] != session or not start["flags"] & 1 or start["flags"] & 6:
                    raise RuntimeError(f"Invalid capture origin: {start}")
            until = time.monotonic() + seconds if seconds is not None else None
            next_control_check = 0
            while not errors:
                now = time.monotonic()
                if until is not None and now >= until:
                    break
                if stop_event is not None and stop_event.is_set():
                    break
                if until is None and stop_event is None and now >= next_control_check:
                    next_control_check = now + 0.02
                    if select.select([connection], [], [], 0)[0]:
                        if connection.recv(1) != b"S":
                            raise ConnectionError("Capture controller disconnected or sent an invalid stop")
                        break
                if read_slot() == 0:
                    raise RuntimeError("Unexpected EOF before STOP")
        finally:
            try:
                fcntl.ioctl(fd, 0x5261)
                until = time.monotonic() + 3
                while time.monotonic() < until:
                    if read_slot() == 0:
                        break
                else:
                    raise TimeoutError(f"DMA drain timeout: {snapshot(fd)}")
            except Exception as stop_error:
                if not errors:
                    raise
                errors.append(stop_error)
    finally:
        finished.set()
        sender.join()
    status = snapshot(fd)
    if not errors and encoder:
        try:
            if not status["submitted"] == status["completed"] == status["consumed"] > 0:
                raise RuntimeError("Incomplete DMA ownership")
            end = encoder.finish(status)
            connection.sendall(end)
            sent_bytes += len(end)
        except Exception as error:
            errors.append(error)
    if diagnostic_log:
        report = dict(session=session, snapshot=status, sent_bytes=sent_bytes,
                      queue_slots=slots, peak_pending=peak_pending,
                      errors=[str(error) for error in errors], rejected_record=rejected)
        if errors or status["dropped"] or status["failed"]:
            report.update(reads_slot_time_ns_queue=list(reads), sends_slot_time_ns=list(sends))
        try:
            with open(diagnostic_log, "a", encoding="utf-8") as output:
                output.write(json.dumps(report) + "\n")
        except OSError as error:
            print(f"RF diagnostic log unavailable: {error}", file=sys.stderr, flush=True)
    print(json.dumps(dict(snapshot=status, sent_bytes=sent_bytes)), flush=True)
    if errors:
        raise errors[0]
    if (status["session"] != session or status["flags"] != 9 or status["failed"]
            or status["dropped"] or not status["seen"] or status["seen"] % 4
            or not status["submitted"] == status["completed"] == status["consumed"] > 0):
        raise RuntimeError(f"Incomplete DMA session: {status}")
    if finish_transport is None:
        connection.shutdown(socket.SHUT_WR)
    else:
        finish_transport()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    duration = parser.add_mutually_exclusive_group(required=True)
    duration.add_argument("--seconds", type=float)
    duration.add_argument("--until-stop", action="store_true", help="drain on a single S byte from the TCP peer")
    parser.add_argument("--sender-cpu", type=int, help="optional CPU for TCP sends")
    parser.add_argument("--packed", action="store_true", help="send packed EGRC frames")
    parser.add_argument("--diagnostic-log", help="append per-session RF transport evidence")
    args = parser.parse_args()
    if args.seconds is not None and not 0 < args.seconds <= 60:
        parser.error("--seconds must be in (0, 60]")
    if args.until_stop and not args.packed:
        parser.error("--until-stop requires packed capture")
    peer, _, local, _ = os.environ["SSH_CONNECTION"].split()
    with socket.socket() as listener:
        listener.bind((local, 0))
        listener.listen(1)
        listener.settimeout(10)
        print(json.dumps(dict(host=local, port=listener.getsockname()[1])), flush=True)
        connection, addr = listener.accept()
        with connection:
            if addr[0] != peer:
                raise RuntimeError("Capture peer differs from SSH controller")
            continuous = args.packed and args.until_stop
            connection.settimeout(5 if continuous else 1)
            fd = os.open("/dev/endgame-rf-capture", os.O_RDONLY | os.O_NONBLOCK)
            try:
                stream(connection, fd, args.seconds, args.sender_cpu, args.packed, args.diagnostic_log,
                       slots=CONTINUOUS_TCP_SLOTS if continuous else 32)
            finally:
                os.close(fd)


if __name__ == "__main__":
    main()
