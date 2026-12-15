"""Record one lossless 40 MSPS hardware RF session from the DE25-Nano to a packed .lds file.

Publishes the final .lds file atomically only after a clean END frame (zero sample loss).
Stop cleanly at any time with Ctrl-C, --duration, or by creating --stop-file.
"""
import argparse
from decimal import Decimal, InvalidOperation
import json
import os
from pathlib import Path
import queue
import signal
import socket
import subprocess
import threading
import time

if __package__:
    from .rf_capture_wire import receive
else:
    from rf_capture_wire import receive


def parse_duration_seconds(value):
    """Parse positive seconds or [HH:]MM:SS into a float duration."""
    try:
        fields = str(value).split(':')
        if not 1 <= len(fields) <= 3:
            raise ValueError('duration syntax')
        seconds = Decimal(0)
        for i, field in enumerate(fields):
            v = Decimal(field)
            if not v.is_finite() or v < 0 or (len(fields) > 1 and i > 0 and v >= 60):
                raise ValueError('duration component')
            if i < len(fields) - 1 and v != int(v):
                raise ValueError('fractional duration component')
            seconds = seconds * 60 + v
        if seconds <= 0:
            raise ValueError('duration must be positive')
        return float(seconds)
    except (InvalidOperation, OverflowError):
        raise ValueError('invalid duration') from None


class CaptureDiskWriter:
    """Buffer disk stalls off the socket thread, with bounded memory and backpressure."""

    def __init__(self, sink, chunk_bytes=4*1024*1024, chunks=64):
        self.sink = sink
        self.chunk_bytes = chunk_bytes
        self.pending = queue.Queue(chunks)
        self.buffer = bytearray()
        self.error = None
        self.bytes_written = 0
        self.max_disk_write_s = 0
        self.peak_queued_chunks = 0
        self.worker = threading.Thread(target=self._drain)

    def _drain(self):
        try:
            while True:
                chunk = self.pending.get()
                if chunk is None:
                    return
                started = time.monotonic()
                if self.sink.write(chunk) != len(chunk):
                    raise OSError('Short RF disk write')
                self.max_disk_write_s = max(self.max_disk_write_s, time.monotonic()-started)
                self.bytes_written += len(chunk)
        except BaseException as error:
            self.error = error

    def _put(self, item):
        while self.error is None:
            try:
                self.pending.put(item, timeout=.1)
                self.peak_queued_chunks = max(self.peak_queued_chunks, self.pending.qsize())
                return
            except queue.Full:
                continue
        raise self.error

    def write(self, data):
        if self.error is not None:
            raise self.error
        self.buffer.extend(data)
        if len(self.buffer) >= self.chunk_bytes:
            self._put(self.buffer)
            self.buffer = bytearray()
        return len(data)

    def __enter__(self):
        self.worker.start()
        return self

    def __exit__(self, *exc):
        try:
            if self.buffer:
                self._put(self.buffer)
            self._put(None)
        finally:
            self.worker.join()
        if self.error is not None:
            raise self.error


def build_ssh_command(board, *, ssh_config=None, remote_cmd='sh /run/rf_gui_stream.sh'):
    command = ['ssh']
    if ssh_config is not None:
        command.extend(['-F', str(ssh_config)])
    command.extend(['-oBatchMode=yes', '-oConnectTimeout=8', board, remote_cmd])
    return command


def record(args):
    final = args.output.resolve()
    partial = final.with_name(final.name + '.partial')
    if final.exists() or (args.stop_file and args.stop_file.exists()):
        raise FileExistsError('Output exists or stop was already requested')
    duration_arg = getattr(args, 'duration', None)
    max_seconds = parse_duration_seconds(duration_arg) if duration_arg is not None else None
    remote_cmd = getattr(args, 'remote_cmd', 'sh /run/rf_gui_stream.sh')
    ssh_config = getattr(args, 'ssh_config', None)
    command = build_ssh_command(args.board, ssh_config=ssh_config, remote_cmd=remote_cmd)
    stop = threading.Event()
    finished = threading.Event()
    old_handler = signal.signal(signal.SIGINT, lambda *_: stop.set())
    try:
        with partial.open('xb', buffering=0) as sink, subprocess.Popen(command, stdout=subprocess.PIPE) as sender:
            try:
                line = sender.stdout.readline()
                if not line:
                    raise RuntimeError('Board closed before announcing capture socket')
                address = json.loads(line)
                with socket.create_connection((address['host'], address['port']), timeout=15) as conn:
                    deadline = (time.monotonic() + max_seconds) if max_seconds is not None else None
                    def watch():
                        while not finished.wait(.1):
                            timed_out = (deadline is not None and time.monotonic() >= deadline)
                            if stop.is_set() or timed_out or (args.stop_file and args.stop_file.exists()):
                                try:
                                    conn.sendall(b'S')
                                except OSError:
                                    pass  # The receiving thread reports any lost connection.
                                return
                    control = threading.Thread(target=watch)
                    control.start()
                    try:
                        with CaptureDiskWriter(sink) as writer:
                            result = receive(conn, writer)
                    finally:
                        finished.set()
                        control.join()
                if sender.wait(timeout=15):
                    raise RuntimeError('Board rejected the recording')
                if writer.bytes_written != result['samples'] * 5 // 4 or not result['samples']:
                    raise ValueError('Sample count and disk output do not match')
                os.fsync(sink.fileno())
                result.update(peak_queued_chunks=writer.peak_queued_chunks,
                              slowest_disk_write_seconds=writer.max_disk_write_s)
            finally:
                if sender.poll() is None:
                    sender.terminate()
    finally:
        signal.signal(signal.SIGINT, old_handler)
    if os.name == 'nt':
        partial.rename(final)  # On Windows rename fails if the destination now exists.
    else:
        os.link(partial, final)
        partial.unlink()
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('output', type=Path, help='Destination packed 10-bit .lds file path')
    parser.add_argument('--board', default='root@ldendgame.local',
                        help='SSH target or alias for the DE25-Nano board (default: root@ldendgame.local)')
    parser.add_argument('--ssh-config', type=Path, default=None,
                        help='Optional SSH config file (uses ~/.ssh/config if omitted)')
    parser.add_argument('--duration', default=None,
                        help='Optional capture duration in seconds or HH:MM:SS (otherwise stop with Ctrl-C)')
    parser.add_argument('--remote-cmd', default='sh /run/rf_gui_stream.sh',
                        help='Remote board capture launcher command')
    parser.add_argument('--stop-file', type=Path, help='Create this file to end the capture cleanly')
    print(json.dumps(record(parser.parse_args(argv))), flush=True)


if __name__ == '__main__':
    main()
