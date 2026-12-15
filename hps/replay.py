"""Run the HPS capture service with a finite RTL recording instead of hardware.

Example: python -m hps.replay sim/hps_dma/hps_dma_capture.bin --session-id 401
Start host/tcp_recording.py first. No Linux device driver is opened by this tool.
"""
import argparse
from pathlib import Path
import signal
import socket
import sys

from host.recording import HEADER, MAGIC, MAX_SAMPLES
from .backend import CaptureError
from .capture import capture
from .registers import RegisterBackend
from .sim_device import CsrReplayDevice


class SessionSource:
    """Select one finite session from a multi-session fixture, with bounded reads."""
    def __init__(self, source, session_id):
        self.source, self.session_id = source, session_id
        self.pending = b''
        self.started = self.ended = False

    def read(self, size):
        if size <= 0:
            return b''
        result = bytearray()
        while len(result) < size:
            if self.pending:
                take = min(size-len(result), len(self.pending))
                result.extend(self.pending[:take])
                self.pending = self.pending[take:]
                continue
            if self.ended:
                break
            header = self.source.read(HEADER.size)
            if len(header) != HEADER.size:
                raise CaptureError('fixture has no complete requested session')
            tag, sid, _, _, count, flags = HEADER.unpack(header)
            kind = tag & 0xffff
            if tag & ~0xffff != MAGIC or kind not in (1, 2) or flags:
                raise CaptureError('invalid fixture header')
            if kind == 1 and not 1 <= count <= MAX_SAMPLES:
                raise CaptureError('invalid fixture sample count')
            size_body = (((count+3)//4)*8 if kind == 1 else 0)+8
            body = self.source.read(size_body)
            if len(body) != size_body:
                raise CaptureError('truncated fixture frame')
            if self.started and sid != self.session_id:
                raise CaptureError('fixture session changed without END')
            if sid == self.session_id:
                self.started = True
                self.pending = header+body
                self.ended = kind == 2
        return bytes(result)


class SocketSink:
    """Bounded batching; DMA views never escape the synchronous capture callback."""
    def __init__(self, connection, capacity=65536):
        if not 1 <= capacity <= 1024*1024:
            raise ValueError('invalid network buffer size')
        self.connection, self.capacity = connection, capacity
        self.pending = bytearray()

    def send(self, data):
        view = memoryview(data)
        while view:
            take = min(self.capacity-len(self.pending), len(view))
            self.pending.extend(view[:take])
            view = view[take:]
            if len(self.pending) == self.capacity:
                self.connection.sendall(self.pending)
                self.pending.clear()

    def finish(self):
        if self.pending:
            self.connection.sendall(self.pending)
            self.pending.clear()
        self.connection.shutdown(socket.SHUT_WR)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('fixture', type=Path)
    parser.add_argument('--session-id', type=int, required=True)
    parser.add_argument('--host', default='127.0.0.1')
    parser.add_argument('--port', type=int, default=9900)
    parser.add_argument('--slots', type=int, default=8)
    parser.add_argument('--buffer-bytes', type=int, default=1024*1024)
    parser.add_argument('--timeout', type=float, default=5)
    args = parser.parse_args()
    if not 0 <= args.session_id < 1 << 64 or not 1 <= args.port <= 65535 or args.timeout <= 0:
        parser.error('invalid session ID, port or timeout')
    stop = False
    def request_stop(*_):
        nonlocal stop
        stop = True
    old_handler = signal.signal(signal.SIGINT, request_stop)
    try:
        with args.fixture.open('rb') as file:
            device = CsrReplayDevice(SessionSource(file, args.session_id), args.slots, args.buffer_bytes)
            backend = RegisterBackend(device, device.buffers)
            with socket.create_connection((args.host, args.port), timeout=args.timeout) as connection:
                sink = SocketSink(connection)
                result = capture(backend, sink.send, args.session_id, timeout=args.timeout,
                                 stop_requested=lambda: stop)
                sink.finish()
        print(f'Replayed session {result.session_id}: {result.samples} retained samples, '
              f'{result.dropped} drops, {result.bytes_sent} LDRF bytes. '
              'Check the PC receiver for recording commit status.')
    except (OSError, ValueError, CaptureError) as error:
        print(f'Capture failed: {error}', file=sys.stderr)
        return 1
    finally:
        signal.signal(signal.SIGINT, old_handler)
    return 0


if __name__ == '__main__':
    sys.exit(main())
