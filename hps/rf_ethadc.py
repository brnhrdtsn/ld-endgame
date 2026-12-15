"""Send live DE25 ADC RF to a museLD udp:// listener on the controlling PC."""
import argparse
import ctypes
import os
from pathlib import Path
import queue
import select
import signal
import socket
import struct
import threading


def wait_for_audio(lock_path, stopped):
    """Let a running sinc replay finish, or a live ADC owner switch to Cubic."""
    import fcntl
    notify = os.environ.get("NOTIFY_SOCKET")
    with open(lock_path, "a") as lock:
        while not stopped.is_set():
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return True
            except BlockingIOError:
                if notify:
                    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as sock:
                        sock.sendto(b"EXTEND_TIMEOUT_USEC=20000000\nSTATUS=Waiting for audio to release the sinc decoder",
                                    "\0" + notify[1:] if notify.startswith("@") else notify)
                stopped.wait(1)
    return False


class EthadcSender:
    payload_size = 1440

    def __init__(self, peer, port, source_port=0, *, use_sendmmsg=False, jumbo=False):
        library = ctypes.CDLL(str(Path(__file__).with_name("ethadc_packets.so")))
        self.emit = library.ethadc_send_mmsg if use_sendmmsg else library.ethadc_send
        if jumbo:
            self.payload_size = 8950
            self.emit = library.ethadc_send_jumbo
        self.emit.argtypes = [ctypes.c_int, ctypes.c_uint64, ctypes.c_char_p,
                              ctypes.c_size_t, ctypes.c_int]
        self.emit.restype = ctypes.c_int
        self.tail = b""
        self.packets = 0
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            if jumbo:
                # Linux IP_PMTUDISC_DO. Fail on a short path MTU instead of fragmenting.
                self.sock.setsockopt(socket.IPPROTO_IP, getattr(socket, "IP_MTU_DISCOVER", 10), 2)
            self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 1 << 20)
            # Native sendmmsg uses the file descriptor directly.
            self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDTIMEO, struct.pack("@ll", 1, 0))
            self.sock.bind(("", source_port))
            self.sock.connect((peer, port))
        except BaseException:
            self.close()
            raise

    def _send(self, data, size, end):
        rc = self.emit(self.sock.fileno(), self.packets, data, size, end)
        if rc:
            raise OSError(rc, os.strerror(rc))
        if self.packets == 0 and os.environ.get("NOTIFY_SOCKET"):
            address = os.environ["NOTIFY_SOCKET"]
            with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as notify:
                notify.sendto(b"READY=1", "\0" + address[1:] if address.startswith("@") else address)
        self.packets += (size + self.payload_size - 1) // self.payload_size

    def wait_for_receiver(self):
        if not select.select([self.sock], [], [], 30)[0]:
            raise TimeoutError("Timed out waiting for the museLD UDP subscription")
        if self.sock.recv(64) != b"ETHADC":
            raise ValueError("Invalid ethadc subscription")

    def sendall(self, block):
        if not block:
            return
        data = self.tail + bytes(block)
        whole = (len(data) - 1) // self.payload_size * self.payload_size
        if whole:
            self._send(data, whole, False)
        self.tail = data[whole:]

    def finish(self):
        if not self.tail:
            raise ValueError("Empty ethadc stream")
        self._send(self.tail, len(self.tail), True)
        self.tail = b""

    def close(self):
        self.sock.close()


class QueuedSender:
    """Overlap packing and UDP transmission with bounded backpressure."""

    def __init__(self, sender, cpu):
        self.sender = sender
        self.pending = queue.Queue(8)
        self.aborted = threading.Event()
        self.error = None
        self.worker = threading.Thread(target=self._transmit, args=(cpu,))
        self.worker.start()

    def _transmit(self, cpu):
        try:
            if cpu is not None:
                os.sched_setaffinity(0, {cpu})
            while True:
                block = self.pending.get()
                if self.aborted.is_set():
                    return
                if block is None:
                    self.sender.finish()
                    return
                self.sender.sendall(block)
        except BaseException as error:
            self.error = error

    def _submit(self, block):
        while self.worker.is_alive():
            try:
                self.pending.put(block, timeout=0.05)
                return
            except queue.Full:
                continue
        self._check()
        raise RuntimeError("ethadc transmitter has stopped")

    def _check(self):
        if self.error is not None:
            raise self.error

    def sendall(self, block):
        if block:
            self._submit(bytes(block))

    def finish(self):
        self._submit(None)
        self.worker.join()
        self._check()

    def close(self):
        self.aborted.set()
        try:
            self.pending.put_nowait(None)
        except queue.Full:
            pass  # An in-flight send has a socket timeout and will observe abort.
        self.worker.join()


def main():
    from rf_block_encoder import PackedStream
    from rf_live_tcp import stream
    from rf_capture_wire import DATA

    class PackedPayload(PackedStream):
        def frame(self, kind, payload=b""):
            self.sequence += 1
            self.sent += len(payload) // 5 * 4
            return payload if kind == DATA else b""

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--receiver", help="destination IPv4 address (default: controlling SSH peer)")
    parser.add_argument("--port", type=int, default=5000)
    parser.add_argument("--jumbo", action="store_true", help="use 8950-byte RF payloads (requires a 9000-byte path MTU)")
    ports = parser.add_mutually_exclusive_group()
    ports.add_argument("--source-port", type=int, default=0, help="local port for a passive receiver")
    ports.add_argument("--subscribe-port", type=int,
                        help="wait for the controlling PC to subscribe on this HPS port")
    parser.add_argument("--seconds", type=float, help="default: run until SIGINT or SIGTERM")
    parser.add_argument("--sender-cpu", type=int)
    parser.add_argument("--pack-cpu", type=int,
                        help="pack on this CPU and overlap batched UDP sends on the sender CPU")
    args = parser.parse_args()
    if not 1 <= args.port <= 65535 or (args.seconds is not None and not 0 < args.seconds < float("inf")):
        parser.error("invalid port or duration")
    if args.subscribe_port is not None and not 1 <= args.subscribe_port <= 65535:
        parser.error("invalid subscription port")
    stopped = threading.Event()
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, lambda *_: stopped.set())
    audio_lock = os.environ.get("ENDGAME_ETHADC_AUDIO_LOCK")
    if audio_lock and not wait_for_audio(audio_lock, stopped):
        return
    peer = args.receiver or os.environ.get("SSH_CONNECTION", "").partition(" ")[0]
    if not peer:
        parser.error("specify --receiver outside SSH")
    if not 0 <= args.source_port <= 65535:
        parser.error("invalid source port")
    split = args.pack_cpu is not None
    sender = EthadcSender(peer, args.port, args.subscribe_port or args.source_port,
                          use_sendmmsg=split, jumbo=args.jumbo)
    try:
        if args.subscribe_port:
            sender.wait_for_receiver()
        fd = os.open("/dev/endgame-rf-capture", os.O_RDONLY | os.O_NONBLOCK)
        try:
            transport = QueuedSender(sender, args.sender_cpu) if split else sender
            try:
                stream(transport, fd, args.seconds, args.pack_cpu if split else args.sender_cpu,
                       encoder=PackedPayload(), stop_event=stopped, finish_transport=transport.finish)
            finally:
                if split:
                    transport.close()
            print(f"ethadc complete: {sender.packets} datagrams", flush=True)
        finally:
            os.close(fd)
    finally:
        sender.close()


if __name__ == "__main__":
    main()

