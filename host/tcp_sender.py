"""Replay simulated LDRF over TCP with bounded chunks and optional pacing.

Backpressure slows replay; this is not a model of a non-stoppable physical ADC.
"""
import argparse
from pathlib import Path
import socket
import sys
import time

WIRE_RATE = 40_000_000 / 512 * 1080  # Full 512-sample DATA frames, bytes/second.


def send_stream(connection, source, rate=WIRE_RATE, chunk_size=65536):
    if rate < 0 or not 1 <= chunk_size <= 1024*1024:
        raise ValueError('invalid rate or chunk size')
    start = time.perf_counter()
    sent = 0
    while chunk := source.read(chunk_size):
        # Pace before each chunk; cap bursts to one chunk after a long stall.
        if rate:
            delay = sent / rate - (time.perf_counter()-start)
            if delay > 0:
                time.sleep(delay)
            elif delay < -chunk_size/rate:
                start = time.perf_counter()-sent/rate
        connection.sendall(chunk)
        sent += len(chunk)
    connection.shutdown(socket.SHUT_WR)
    return sent


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('capture', type=Path)
    parser.add_argument('--host', default='127.0.0.1')
    parser.add_argument('--port', type=int, default=9900)
    parser.add_argument('--rate-mbps', type=float, default=WIRE_RATE/1e6,
                        help='decimal MB/s (default 84.375); 0 sends without pacing')
    parser.add_argument('--chunk-size', type=int, default=65536)
    parser.add_argument('--timeout', type=float, default=10)
    args = parser.parse_args()
    if args.rate_mbps < 0 or args.timeout <= 0 or not 1 <= args.chunk_size <= 1024*1024:
        parser.error('invalid rate, timeout or chunk size')
    try:
        with socket.create_connection((args.host, args.port), timeout=args.timeout) as connection:
            with args.capture.open('rb') as source:
                sent = send_stream(connection, source, args.rate_mbps*1e6, args.chunk_size)
        print(f'Sent {sent} bytes; consult receiver for validation/commit status.')
    except (OSError, KeyboardInterrupt) as error:
        print(f'Sender failed: {error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
