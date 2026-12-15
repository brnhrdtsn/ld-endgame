"""Receive one LDRF TCP connection; bind to loopback unless explicitly changed."""
import argparse
from pathlib import Path
import socket
import sys
if __package__:
    from .recording import RecordingError
    from .stream_recording import record
else:
    from recording import RecordingError
    from stream_recording import record


def receive(connection, output, encoding='lds', backend='auto', timeout=10):
    if timeout <= 0:
        raise ValueError('timeout must be positive')
    connection.settimeout(timeout)
    # Fixed user-space buffering; socket/OS buffers are separately bounded.
    with connection.makefile('rb', buffering=1024*1024) as source:
        return record(source, output, encoding, backend)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bind', default='127.0.0.1')
    parser.add_argument('--port', type=int, default=9900)
    parser.add_argument('--timeout', type=float, default=10, help='accept/read idle timeout in seconds')
    parser.add_argument('--output-dir', type=Path, required=True)
    parser.add_argument('--format', choices=('lds', 's16'), default='lds')
    parser.add_argument('--backend', choices=('auto', 'native', 'python'), default='auto')
    args = parser.parse_args()
    if args.timeout <= 0 or not 0 <= args.port <= 65535:
        parser.error('invalid timeout or port')
    try:
        with socket.socket() as listener:
            listener.bind((args.bind, args.port))
            listener.listen(1)
            listener.settimeout(args.timeout)
            print(f'Listening on {listener.getsockname()}', flush=True)
            connection, address = listener.accept()
            with connection:
                print(f'Receiving from {address}', flush=True)
                total = receive(connection, args.output_dir, args.format, args.backend, args.timeout)
        print(f'Completed {total} session(s); inspect .complete/.lossy directories and metadata.')
    except (OSError, RecordingError, KeyboardInterrupt) as error:
        print(f'Recording failed: {error}. Uncommitted sessions remain .partial.', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
