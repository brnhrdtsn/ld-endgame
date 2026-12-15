"""Stream a packed LDS or lossless FLAC (.ldf/.flac) RF recording to the DE25-Nano.

Two connection modes:
  --board <ssh-target>  Turnkey mode: SSHes to the DE25-Nano, preempts live ADC via
                        stream_lease, allocates a fresh session, starts the board
                        receiver, streams the RF file, and returns to live ADC.
  --host <ip-or-host>   Direct mode: connects directly to an already-listening RFS1
                        receiver on TCP --port (default 5821).

If neither --duration nor --samples is given, streams from --start/--source-first
to the end of the file (aligned to 16 samples, up to the 2-hour session limit).
"""
import argparse
import base64
from contextlib import nullcontext
from decimal import Decimal, InvalidOperation
import json
import shutil
import socket
import subprocess
import sys
import time
from pathlib import Path

if __package__:
    from .rf_stream import send, send_reader
else:
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from host.rf_stream import send, send_reader

RF_RATE = 40_000_000
MAX_RF_SAMPLES = 7200 * RF_RATE

_REMOTE_LAUNCHER = r"""
import json, os, select, signal, subprocess, sys, threading
sys.path.insert(0, '/run/endgame-ui')
from hps.rf_source_owner import stream_lease, next_session

samples = int(sys.argv[1])
trace = (sys.argv[2] == '1')
peer, _, local, _ = os.environ['SSH_CONNECTION'].split()
runtime = '/run/endgame-ui/playback.json'

with stream_lease(runtime):
    session = next_session(runtime)
    cmd = [
        sys.executable, '-u', '-m', 'hps.efm_network_run',
        '--run', '--packed-rf',
        '--session', str(session),
        '--samples', str(samples),
        '--bind', local,
        '--peer', peer,
    ]
    if trace:
        cmd.append('--trace')
    env = dict(os.environ, PYTHONPATH='/run/endgame-efm', ENDGAME_RF_MODE='stream')
    child = subprocess.Popen(
        cmd, cwd='/run/endgame-efm', env=env,
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )
    done = threading.Event()
    def watch_stdin():
        try:
            while not done.is_set():
                r, _, _ = select.select([0], [], [], 0.2)
                if r:
                    if not os.read(0, 1):
                        break
        except OSError:
            pass
        if not done.is_set() and child.poll() is None:
            try:
                child.send_signal(signal.SIGINT)
            except OSError:
                pass
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.terminate()
    watcher = threading.Thread(target=watch_stdin)
    watcher.start()
    announced = False
    tail = []
    try:
        for line in child.stdout:
            s = line.strip()
            if s:
                tail.append(s)
                if len(tail) > 20:
                    del tail[:-20]
            if not announced and 'LISTENING' in line:
                print(json.dumps({'host': local, 'port': 5821, 'session': session}), flush=True)
                announced = True
        rc = child.wait()
    finally:
        done.set()
        watcher.join(timeout=2)
        if child.poll() is None:
            child.terminate()
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
    if not announced:
        raise SystemExit('DE25 receiver failed before listening: ' + ' | '.join(tail[-5:]))
    if rc:
        raise SystemExit(f'DE25 receiver exited {rc}: ' + ' | '.join(tail[-5:]))
    for line in reversed(tail):
        if line.startswith('{') and line.endswith('}'):
            print(line, flush=True)
            break
"""


def parse_time_samples(value):
    """Parse seconds or [HH:]MM:SS into a 16-sample-aligned 40 MSPS RF sample count."""
    try:
        fields = str(value).split(':')
        if not 1 <= len(fields) <= 3:
            raise ValueError('time syntax')
        seconds = Decimal(0)
        for i, field in enumerate(fields):
            v = Decimal(field)
            if not v.is_finite() or v < 0 or (len(fields) > 1 and i > 0 and v >= 60):
                raise ValueError('time component')
            if i < len(fields) - 1 and v != int(v):
                raise ValueError('fractional time component')
            seconds = seconds * 60 + v
        samples = seconds * RF_RATE
        if samples != int(samples) or int(samples) % 16:
            raise ValueError('time must align to 16 RF samples')
        return int(samples)
    except (InvalidOperation, OverflowError):
        raise ValueError('invalid time') from None


def is_compressed_rf(path):
    with Path(path).open('rb') as f:
        magic = f.read(4)
    compressed = magic in (b'fLaC', b'OggS')
    if Path(path).suffix.lower() in ('.ldf', '.flac') and not compressed:
        raise ValueError('unrecognized compressed RF container')
    return compressed


def probe_total_samples(path, compressed, *, ffprobe=None, timeout=30):
    """Return total RF samples available in a packed .lds or lossless FLAC .ldf/.flac file."""
    path = Path(path)
    if not compressed:
        return (path.stat().st_size // 5) * 4
    probe = ffprobe or shutil.which('ffprobe')
    if not probe:
        raise ValueError('ffprobe is required to inspect FLAC RF duration')
    proc = subprocess.run(
        [probe, '-v', 'error', '-show_entries',
         'stream=codec_name,sample_rate,channels,bits_per_raw_sample,duration_ts,duration',
         '-of', 'json', str(path)],
        capture_output=True, text=True, timeout=timeout, check=True,
    )
    streams = json.loads(proc.stdout)['streams']
    if (len(streams) != 1 or streams[0].get('codec_name') != 'flac'
            or streams[0].get('channels') != 1
            or int(streams[0].get('bits_per_raw_sample', 0)) != 16):
        raise ValueError('expected mono 16-bit FLAC RF')
    stream = streams[0]
    if stream.get('duration_ts') is not None:
        return int(stream['duration_ts'])
    if stream.get('duration') is not None and stream.get('sample_rate'):
        return int(Decimal(str(stream['duration'])) * int(stream['sample_rate']))
    raise ValueError('could not determine FLAC RF duration; specify --duration or --samples')


def resolve_extent(recording, compressed, *, samples=None, duration=None,
                   source_first=None, start=None, first=39900000, ffprobe=None):
    """Resolve (source_first, count) aligned to 16 RF samples."""
    if start is not None:
        resolved_start = parse_time_samples(start)
    elif source_first is not None:
        resolved_start = source_first
    elif duration is None and samples is not None:
        resolved_start = first
    else:
        resolved_start = 0

    if duration is not None:
        count = parse_time_samples(duration)
    elif samples is not None:
        count = samples
    else:
        total = probe_total_samples(recording, compressed, ffprobe=ffprobe)
        avail = total - resolved_start
        if avail > MAX_RF_SAMPLES:
            avail = MAX_RF_SAMPLES
        count = avail - (avail % 16)

    if not isinstance(count, int) or count <= 0 or count % 16:
        raise ValueError('positive 16-sample-aligned RF duration required')
    if count > MAX_RF_SAMPLES:
        raise ValueError('RF extent exceeds 2-hour hardware session limit')
    return resolved_start, count


def build_ssh_command(board, samples, *, ssh_config=None, remote_trace=False):
    encoded = base64.b64encode(_REMOTE_LAUNCHER.encode('utf-8')).decode('ascii')
    remote = (
        f"python3 -u -c 'import base64; exec(base64.b64decode(\"{encoded}\").decode())' "
        f"{int(samples)} {'1' if remote_trace else '0'}"
    )
    cmd = ['ssh']
    if ssh_config is not None:
        cmd.extend(['-F', str(ssh_config)])
    cmd.extend(['-oBatchMode=yes', '-oConnectTimeout=10', board, remote])
    return cmd


def _start_board_receiver(board, samples, *, ssh_config=None, remote_trace=False):
    cmd = build_ssh_command(board, samples, ssh_config=ssh_config, remote_trace=remote_trace)
    proc = subprocess.Popen(
        cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    line = proc.stdout.readline()
    if not line:
        err = proc.stderr.read().strip()
        proc.wait(timeout=10)
        raise RuntimeError(f'DE25 receiver failed to start: {err or "no handshake"}')
    try:
        info = json.loads(line)
    except json.JSONDecodeError as exc:
        err = proc.stderr.read().strip()
        proc.terminate()
        proc.wait(timeout=10)
        raise RuntimeError(f'Unexpected DE25 handshake {line.strip()!r}: {err}') from exc
    if 'host' not in info or 'port' not in info:
        proc.terminate()
        proc.wait(timeout=10)
        raise RuntimeError(f'Incomplete DE25 handshake: {info}')
    return proc, info


def _finish_board_receiver(proc, *, abort=False, timeout=30):
    if abort:
        try:
            if proc.stdin and not proc.stdin.closed:
                proc.stdin.close()
        except OSError:
            pass
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.terminate()
            proc.wait(timeout=5)
        return None
    out = proc.stdout.read()
    err = proc.stderr.read()
    try:
        if proc.stdin and not proc.stdin.closed:
            proc.stdin.close()
    except OSError:
        pass
    rc = proc.wait(timeout=timeout)
    if rc:
        raise RuntimeError(f'DE25 receiver failed (exit {rc}): {(err or out).strip()}')
    for line in reversed(out.splitlines()):
        s = line.strip()
        if s.startswith('{') and s.endswith('}'):
            try:
                return json.loads(s)
            except json.JSONDecodeError:
                pass
    return None


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('recording', type=Path, help='Path to packed .lds or lossless FLAC .ldf/.flac file')
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument('--board', help='SSH target for turnkey DE25-Nano replay (e.g. root@ldendgame.local)')
    target.add_argument('--host', help='Direct TCP host of an already-listening DE25 RFS1 receiver')
    parser.add_argument('--ssh-config', type=Path, help='Optional SSH config file (used with --board)')
    parser.add_argument('--port', type=int, default=5821, help='Direct TCP port (default: 5821)')
    parser.add_argument('--first', type=int, default=39900000,
                        help='Starting RF sample index presented to the decoder (default: 39900000)')
    extent = parser.add_mutually_exclusive_group()
    extent.add_argument('--samples', type=int, help='Exact RF sample count (aligned to 16); omit for full file')
    extent.add_argument('--duration', help='RF duration in seconds or HH:MM:SS; omit for full file')
    offset = parser.add_mutually_exclusive_group()
    offset.add_argument('--source-first', type=int, help='File RF sample offset')
    offset.add_argument('--start', help='RF start time in seconds or HH:MM:SS')
    parser.add_argument('--ffmpeg', help='Optional path to ffmpeg executable (for FLAC/.ldf)')
    parser.add_argument('--ffprobe', help='Optional path to ffprobe executable (for FLAC/.ldf)')
    parser.add_argument('--timeout', type=float, default=15, help='Socket timeout in seconds (default: 15)')
    parser.add_argument('--window-chunks', type=int, choices=range(2, 17), metavar='2..16', default=16,
                        help='Maximum unacknowledged chunks (FPGA still uses two banks)')
    parser.add_argument('--trace', type=Path, help='Save last 8192 PC read/send/ACK timings (no RF data)')
    parser.add_argument('--remote-trace', action='store_true',
                        help='Enable board-side upload/receive trace (with --board)')
    parser.add_argument('--prefetch-banks', type=int, choices=range(2, 129), metavar='2..128', default=None,
                        help='FLAC RAM prebuffer in 52 ms blocks (default: 16 for FLAC); >2 primes before connecting')
    args = parser.parse_args(argv)

    compressed = is_compressed_rf(args.recording)
    source_first, count = resolve_extent(
        args.recording, compressed,
        samples=args.samples, duration=args.duration,
        source_first=args.source_first, start=args.start,
        first=args.first, ffprobe=args.ffprobe,
    )
    prefetch = args.prefetch_banks if args.prefetch_banks is not None else (16 if compressed else 2)

    reader = None
    if compressed:
        from host.rf_flac import FlacRF
        reader = FlacRF(
            args.recording, source_first, count,
            ffmpeg=args.ffmpeg, ffprobe=args.ffprobe, prefetch_banks=prefetch,
        )

    trace = None
    if args.trace:
        from host.rf_send_trace import SendTrace
        trace = SendTrace(args.trace)

    board_proc = None
    board_info = None
    aborted = False
    try:
        with reader if reader is not None else nullcontext():
            if reader is not None and prefetch > 2:
                reader.prefill()
            if args.board:
                board_proc, board_info = _start_board_receiver(
                    args.board, count, ssh_config=args.ssh_config, remote_trace=args.remote_trace,
                )
                host, port = board_info['host'], int(board_info['port'])
            else:
                host, port = args.host, args.port

            with socket.create_connection((host, port), timeout=args.timeout) as connection:
                started = time.monotonic()
                if compressed:
                    result = send_reader(
                        connection, reader, args.first, count,
                        window_chunks=args.window_chunks, trace=trace,
                    )
                else:
                    result = send(
                        connection, args.recording, args.first, count,
                        source_first=source_first, window_chunks=args.window_chunks, trace=trace,
                    )
                result.update(
                    seconds=time.monotonic() - started,
                    source_format='flac' if compressed else 'lds',
                    source_first=source_first,
                    rf_rate=RF_RATE,
                )
            if reader is not None:
                reader.finish()

        if board_proc is not None:
            board_result = _finish_board_receiver(board_proc, abort=False)
            result['session'] = board_info.get('session')
            if board_result is not None:
                result['board_status'] = board_result.get('status')
        print(json.dumps(result), flush=True)
    except BaseException:
        aborted = True
        if board_proc is not None:
            _finish_board_receiver(board_proc, abort=True)
        raise
    finally:
        if trace is not None:
            trace.close()
        if board_proc is not None and not aborted and board_proc.poll() is None:
            _finish_board_receiver(board_proc, abort=True)


if __name__ == '__main__':
    main()
