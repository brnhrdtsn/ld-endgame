"""Pre-generated file benchmark; includes final fsync, excludes input generation.

Uses a temporary directory under the specified workspace path, cleaned on exit.
OS caching may affect reads/writes; this is not a network or sustained disk test.
"""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import tempfile
import time
import zlib
from recording import HEADER, MAGIC
from stream_recording import record, pack_lds


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--blocks', type=int, default=262144)
    parser.add_argument('--repeats', type=int, default=3)
    parser.add_argument('--work-dir', type=Path, default=Path('sim/build'))
    parser.add_argument('--report', type=Path)
    parser.add_argument('--backend', choices=('python', 'native'), default='native')
    args = parser.parse_args()
    if args.blocks < 1 or args.repeats < 1:
        parser.error('blocks and repeats must be positive')
    args.work_dir.mkdir(parents=True, exist_ok=True)
    results = []
    # Four varied frames cover every ADC code; prepare hashes independently.
    patterns = [tuple((i*7+k*113) % 1024 for i in range(512)) for k in range(4)]
    payloads = [struct.pack('<512H', *v) for v in patterns]
    expected_blocks = {'lds': [pack_lds(v) for v in patterns],
                       's16': [struct.pack('<512h', *((x-512)*64 for x in v)) for v in patterns]}
    expected = {key: hashlib.sha256() for key in expected_blocks}
    with tempfile.TemporaryDirectory(dir=args.work_dir, prefix='rf_bench_') as directory:
        root = Path(directory)
        capture = root/'input.ldrf'
        with capture.open('wb', buffering=1024*1024) as stream:
            for n in range(args.blocks):
                data = HEADER.pack(MAGIC|1, 1, n, n*512, 512, 0)+payloads[n%4]
                stream.write(data+struct.pack('<Q', zlib.crc32(data)))
                for key, blocks in expected_blocks.items():
                    expected[key].update(blocks[n%4])
            data = HEADER.pack(MAGIC|2, 1, args.blocks, args.blocks*512, 0, 0)
            stream.write(data+struct.pack('<Q', zlib.crc32(data)))
        for encoding in ('lds', 's16'):
            for run in range(args.repeats):
                output = root/f'{encoding}_{run}'
                start = time.perf_counter()
                with capture.open('rb', buffering=1024*1024) as source:
                    record(source, output, encoding, args.backend)
                elapsed = time.perf_counter()-start
                raw = output/f'session_1.complete/capture.{encoding}'
                with raw.open('rb') as file:
                    digest = hashlib.file_digest(file, 'sha256').hexdigest()
                if digest != expected[encoding].hexdigest():
                    raise RuntimeError('Output hash mismatch')
                result = dict(backend=args.backend, encoding=encoding, run=run+1,
                    samples=args.blocks*512, seconds=elapsed,
                    msps=args.blocks*512/elapsed/1e6, sha256=digest)
                results.append(result)
                print(json.dumps(result), flush=True)
                # Only remove the exact generated large raw file after checking it.
                raw.unlink()
    if args.report:
        args.report.write_text(json.dumps(results, indent=2)+'\n', encoding='utf-8')


if __name__ == '__main__':
    main()
