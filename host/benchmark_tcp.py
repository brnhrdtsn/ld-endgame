"""Hash-verified paced loopback capture; input generation is outside timing."""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import tempfile
import time
import zlib

from recording import HEADER, MAGIC
from stream_recording import pack_lds
from tcp_sender import send_stream, WIRE_RATE
from test_tcp_recording import transfer


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--seconds', type=float, default=10)
    parser.add_argument('--report', type=Path, default=Path('sim/build/tcp_benchmark.json'))
    args = parser.parse_args()
    if not 0 < args.seconds <= 300:
        parser.error('seconds must be between 0 and 300')
    blocks = round(args.seconds*40_000_000/512)
    if blocks < 1:
        parser.error('duration is too short')
    args.report.parent.mkdir(parents=True, exist_ok=True)
    patterns = [tuple((i*7+k*113) % 1024 for i in range(512)) for k in range(4)]
    payload = [struct.pack('<512H', *p) for p in patterns]
    reference = {'lds': [pack_lds(p) for p in patterns],
                 's16': [struct.pack('<512h', *((v-512)*64 for v in p)) for p in patterns]}
    hashes = {key: hashlib.sha256() for key in reference}
    results = []
    with tempfile.TemporaryDirectory(dir=args.report.parent, prefix='tcp_bench_') as directory:
        root = Path(directory)
        source = root/'input.ldrf'
        with source.open('wb', buffering=1024*1024) as file:
            for n in range(blocks):
                data = HEADER.pack(MAGIC|1, 1, n, n*512, 512, 0)+payload[n%4]
                file.write(data+struct.pack('<Q', zlib.crc32(data)))
                for key in hashes:
                    hashes[key].update(reference[key][n%4])
            data = HEADER.pack(MAGIC|2, 1, blocks, blocks*512, 0, 0)
            file.write(data+struct.pack('<Q', zlib.crc32(data)))
        for encoding in reference:
            output = root/encoding
            send_times = []
            def sender(connection):
                begin = time.perf_counter()
                with source.open('rb', buffering=1024*1024) as file:
                    sent = send_stream(connection, file, WIRE_RATE, 262144)
                send_times.append((time.perf_counter()-begin, sent))
            start = time.perf_counter()
            result = transfer(sender, output, timeout=30, encoding=encoding, backend='native')
            elapsed = time.perf_counter()-start
            if isinstance(result, Exception):
                raise result
            if result != 1:
                raise RuntimeError('unexpected completed session count')
            folder = output/'session_1.complete'
            raw = folder/f'capture.{encoding}'
            with raw.open('rb') as file:
                digest = hashlib.file_digest(file, 'sha256').hexdigest()
            if digest != hashes[encoding].hexdigest():
                raise RuntimeError('TCP output hash mismatch')
            meta = json.loads((folder/'metadata.json').read_text())
            if meta['total_dropped'] or meta['received_samples'] != blocks*512:
                raise RuntimeError('TCP sample totals mismatch')
            entry = dict(encoding=encoding, samples=blocks*512, elapsed_seconds=elapsed,
                         end_to_end_msps=blocks*512/elapsed/1e6,
                         sender_seconds=send_times[0][0], wire_bytes=send_times[0][1],
                         target_msps=40, sha256=digest, dropped=0)
            results.append(entry)
            print(json.dumps(entry), flush=True)
            raw.unlink()
    args.report.write_text(json.dumps(results, indent=2)+'\n', encoding='utf-8')


if __name__ == '__main__':
    main()
