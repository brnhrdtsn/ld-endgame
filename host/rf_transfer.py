"""Bounded PC-to-HPS RF clip transfer. Receipt does not start FPGA playback.

Standard-library-only; copy this file to the Linux board to run the receiver.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import socket
import struct
import tempfile
import time

MAGIC = b'EGRF\x00\x01\r\n'
PREFIX = struct.Struct('!8sI')
BLOCK = 1024 * 1024
MAX_JSON = 4096
DEFAULT_LIMIT = 64 * BLOCK
FIELDS = {'format', 'sample_rate_hz', 'start_sample', 'samples', 'bytes', 'sha256'}


class TransferError(ValueError):
    pass


def exact(connection, count):
    result = bytearray(count)
    offset = 0
    while offset < count:
        got = connection.recv_into(memoryview(result)[offset:])
        if not got:
            raise TransferError('truncated transfer')
        offset += got
    return bytes(result)


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise TransferError('duplicate metadata key')
        result[key] = value
    return result


def read_json(connection):
    magic, size = PREFIX.unpack(exact(connection, PREFIX.size))
    if magic != MAGIC or not 0 < size <= MAX_JSON:
        raise TransferError('invalid protocol version or metadata size')
    try:
        value = json.loads(exact(connection, size), object_pairs_hook=unique_object)
    except (UnicodeError, json.JSONDecodeError) as exc:
        raise TransferError('invalid JSON') from exc
    if not isinstance(value, dict):
        raise TransferError('expected metadata object')
    return value


def write_json(connection, value):
    blob = json.dumps(value, separators=(',', ':'), allow_nan=False).encode('utf-8')
    if len(blob) > MAX_JSON:
        raise TransferError('metadata too large')
    connection.sendall(PREFIX.pack(MAGIC, len(blob)) + blob)


def extent(encoding, start, samples):
    if type(start) is not int or type(samples) is not int or start < 0 or samples <= 0:
        raise TransferError('invalid sample extent')
    if start + samples > (1 << 63) - 1:
        raise TransferError('sample extent overflow')
    if encoding == 'lds':
        if start % 4 or samples % 4:
            raise TransferError('packed lds extents require four-sample alignment')
        return start // 4 * 5, samples // 4 * 5
    if encoding == 's16':
        return start * 2, samples * 2
    raise TransferError('format must be lds or s16')


def validate(metadata, limit):
    if set(metadata) != FIELDS:
        raise TransferError('unexpected metadata fields')
    _, size = extent(metadata['format'], metadata['start_sample'], metadata['samples'])
    if type(metadata['sample_rate_hz']) is not int or metadata['sample_rate_hz'] != 40_000_000:
        raise TransferError('this replay preparation supports 40 MSPS only')
    if type(metadata['bytes']) is not int or metadata['bytes'] != size or size > limit:
        raise TransferError('payload size exceeds receiver limit or disagrees with sample count')
    digest = metadata['sha256']
    if not isinstance(digest, str) or len(digest) != 64 or any(c not in '0123456789abcdef' for c in digest):
        raise TransferError('invalid SHA-256')
    return size


def chunks(source, size):
    while size:
        data = source.read(min(BLOCK, size))
        if not data:
            raise TransferError('source shortened during transfer')
        size -= len(data)
        yield data


def send_clip(connection, path, encoding, start=0, samples=None):
    """Transfer original bytes; require the receiver's verified receipt."""
    with Path(path).open('rb') as source:
        length = os.fstat(source.fileno()).st_size
        group = 5 if encoding == 'lds' else 2
        if length % group:
            raise TransferError('input file ends with a partial sample group')
        total = length // group * (4 if encoding == 'lds' else 1)
        samples = total - start if samples is None else samples
        offset, size = extent(encoding, start, samples)
        if offset + size > length:
            raise TransferError('requested excerpt exceeds source file')
        source.seek(offset)
        digest = hashlib.sha256()
        for data in chunks(source, size):
            digest.update(data)
        metadata = dict(format=encoding, sample_rate_hz=40_000_000,
                        start_sample=start, samples=samples, bytes=size, sha256=digest.hexdigest())
        write_json(connection, metadata)
        ready = read_json(connection)
        if ready != {'status': 'ready'}:
            raise TransferError('receiver rejected clip: ' + str(ready.get('error', ready)))
        source.seek(offset)
        begin = time.perf_counter()
        for data in chunks(source, size):
            connection.sendall(data)
        connection.shutdown(socket.SHUT_WR)
        receipt = read_json(connection)
        if (receipt.get('status') != 'received' or receipt.get('metadata') != metadata
                or receipt.get('playback_started') is not False):
            raise TransferError('receiver did not confirm an intact staged clip: ' + str(receipt))
        seconds = time.perf_counter() - begin
        return dict(receipt, transfer_seconds=seconds, effective_MB_s=size / seconds / 1e6)


def receive_clip(connection, directory, limit=DEFAULT_LIMIT):
    """Publish only a fully received, hashed clip; bounded 1 MiB receive buffer.

    One clip per connection. No remote filename, shell command or FPGA address.
    EOF is required after the declared payload; trailing bytes are an error.
    """
    if type(limit) is not int or limit <= 0:
        raise TransferError('invalid receiver limit')
    directory = Path(directory).resolve()
    partial = None
    published = False
    try:
        metadata = read_json(connection)
        size = validate(metadata, limit)
        directory.mkdir(parents=True, exist_ok=True)
        if shutil.disk_usage(directory).free < size + BLOCK:
            raise TransferError('insufficient free spool space')
        partial = Path(tempfile.mkdtemp(prefix='.partial-', dir=directory))
        write_json(connection, {'status': 'ready'})
        digest = hashlib.sha256()
        buffer = bytearray(min(BLOCK, size))
        remaining = size
        begin = time.perf_counter()
        with (partial / 'payload.rf').open('xb') as output:
            while remaining:
                got = connection.recv_into(memoryview(buffer)[:min(len(buffer), remaining)])
                if not got:
                    raise TransferError('disconnected before declared sample count')
                data = memoryview(buffer)[:got]
                digest.update(data)
                output.write(data)
                remaining -= got
            if connection.recv(1):
                raise TransferError('extra bytes after declared payload')
            if digest.hexdigest() != metadata['sha256']:
                raise TransferError('payload SHA-256 mismatch')
            output.flush()
            os.fsync(output.fileno())
        receipt = dict(status='received', metadata=metadata, playback_started=False,
                       receive_seconds=time.perf_counter() - begin)
        with (partial / 'manifest.json').open('x', encoding='utf-8') as output:
            json.dump(receipt, output, indent=2)
            output.write('\n')
            output.flush()
            os.fsync(output.fileno())
        destination = directory / ('clip-' + partial.name.removeprefix('.partial-'))
        partial.rename(destination)
        published = True
        # A lost acknowledgement leaves the verified clip for operator inspection.
        receipt['directory'] = str(destination)
        write_json(connection, receipt)
        return receipt
    except (OSError, ValueError) as exc:
        try:
            write_json(connection, {'status': 'error', 'error': str(exc)[:512]})
        except OSError:
            pass
        raise
    finally:
        if partial is not None and not published:
            for name in ('payload.rf', 'manifest.json'):
                (partial / name).unlink(missing_ok=True)
            partial.rmdir()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='action', required=True)
    send = sub.add_parser('send')
    send.add_argument('file', type=Path)
    send.add_argument('--host', required=True)
    send.add_argument('--format', choices=('lds', 's16'))
    send.add_argument('--start-sample', type=int, default=0)
    send.add_argument('--samples', type=int)
    receive = sub.add_parser('receive')
    receive.add_argument('--listen', default='127.0.0.1')
    receive.add_argument('--directory', type=Path, required=True)
    receive.add_argument('--max-bytes', type=int, default=DEFAULT_LIMIT)
    for command in (send, receive):
        command.add_argument('--port', type=int, default=9901)
        command.add_argument('--timeout', type=float, default=30)
    args = parser.parse_args()
    if not 0 < args.port < 65536 or not 0 < args.timeout < 3600:
        parser.error('invalid port or timeout')
    try:
        if args.action == 'send':
            encoding = args.format or args.file.suffix.removeprefix('.').lower()
            if encoding not in ('lds', 's16'):
                parser.error('use --format lds or --format s16')
            with socket.create_connection((args.host, args.port), timeout=args.timeout) as connection:
                result = send_clip(connection, args.file, encoding, args.start_sample, args.samples)
        else:
            if args.max_bytes <= 0:
                parser.error('--max-bytes must be positive')
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as server:
                server.bind((args.listen, args.port))
                server.listen(1)
                print(f'Waiting on {args.listen}:{args.port}; one clip, receipt only, no FPGA playback', flush=True)
                connection, _ = server.accept()
                with connection:
                    connection.settimeout(args.timeout)
                    result = receive_clip(connection, args.directory, args.max_bytes)
        print(json.dumps(result, indent=2))
        return 0
    except (OSError, ValueError) as exc:
        parser.exit(1, f'RF transfer failed: {exc}\n')


if __name__ == '__main__':
    raise SystemExit(main())
