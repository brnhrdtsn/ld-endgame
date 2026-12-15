"""Experimental Linux DMA capture sender (requires validated board integration)."""
import argparse
import math
import signal
import socket
import sys

from .backend import CaptureError
from .capture import capture
from .linux_backend import LinuxBackend
from .replay import SocketSink


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device', default='/dev/endgame-dma')
    parser.add_argument('--session-id', type=int, required=True)
    parser.add_argument('--host', default='127.0.0.1')
    parser.add_argument('--port', type=int, default=9900)
    parser.add_argument('--timeout', type=float, default=5)
    parser.add_argument('--duration', type=float,
                        help='request STOP after this many seconds from capture start, then drain')
    args = parser.parse_args()
    if (not 0 <= args.session_id < 1 << 64 or not 1 <= args.port <= 65535
            or not math.isfinite(args.timeout) or args.timeout <= 0):
        parser.error('invalid session ID, port or timeout')
    if args.duration is not None and (not math.isfinite(args.duration) or args.duration <= 0):
        parser.error('duration must be finite and positive')
    stopping = False
    def stop(*_):
        nonlocal stopping
        stopping = True
    old_handler = signal.signal(signal.SIGINT, stop)
    try:
        with LinuxBackend(args.device) as backend:
            with socket.create_connection((args.host, args.port), timeout=args.timeout) as connection:
                sink = SocketSink(connection)
                result = capture(backend, sink.send, args.session_id,
                                 timeout=args.timeout, stop_requested=lambda: stopping,
                                 duration=args.duration)
                sink.finish()
        print(f'Session {result.session_id}: {result.samples} samples, '
              f'{result.dropped} drops. Check PC receiver commit status.')
        return 0
    except (OSError, ValueError, CaptureError) as error:
        print(f'Capture failed: {error}', file=sys.stderr)
        return 1
    finally:
        signal.signal(signal.SIGINT, old_handler)


if __name__ == '__main__':
    sys.exit(main())
