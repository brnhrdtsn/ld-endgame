"""Verified buffered RF conversion and bounded RFP1 register upload.

No physical address or /dev/mem mapping is implied by this module. A qualified
backend supplies ordered, aligned read32/write32 accesses at byte offsets.
"""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import time
import zlib

from host.rf_transfer import DEFAULT_LIMIT, unique_object, validate


def prepare(directory):
    directory = Path(directory)
    receipt = json.loads((directory / 'manifest.json').read_text(), object_pairs_hook=unique_object)
    if receipt.get('status') != 'received' or receipt.get('playback_started') is not False:
        raise ValueError('expected a received, unplayed clip')
    meta = receipt['metadata']
    size = validate(meta, DEFAULT_LIMIT)
    if meta['samples'] % 16:
        raise ValueError('replay requires a complete group of 16 samples')
    with (directory / 'payload.rf').open('rb') as source:
        data = source.read(size + 1)
    if len(data) != size or hashlib.sha256(data).hexdigest() != meta['sha256']:
        raise ValueError('clip extent or SHA-256 mismatch')
    codes = bytearray(meta['samples'] * 2)
    if meta['format'] == 'lds':
        for group in range(0, len(data), 5):
            packed = int.from_bytes(data[group:group+5], 'big')
            struct.pack_into('<4H', codes, group//5*8,
                             *(packed >> shift & 1023 for shift in (30, 20, 10, 0)))
    else:
        for i, (sample,) in enumerate(struct.iter_unpack('<h', data)):
            value = sample + 32768
            if value % 64:
                raise ValueError('s16 is not lossless 10-bit Domesday data')
            struct.pack_into('<H', codes, i*2, value//64)
    return meta, bytes(codes)


def upload(io, meta, codes, timeout=2.0):
    """One clip per cold epoch. Any failure stops; never retry a command blindly."""
    if timeout <= 0 or len(codes) != meta['samples']*2 or len(codes) % 32:
        raise ValueError('invalid upload extent/timeout')
    if any(v > 1023 for (v,) in struct.iter_unpack('<H', codes)):
        raise ValueError('invalid ADC code')
    if (io.read32(0) != 0x52465031 or io.read32(0x14) != meta['samples'] or
        (io.read32(0x18) | io.read32(0x40) << 32) != meta['start_sample'] or
        io.read32(0x1c) != meta['sample_rate_hz']):
        raise ValueError('FPGA identity or clip geometry mismatch')

    def idle():
        deadline = time.monotonic() + timeout
        while True:
            status = io.read32(4)
            if status & 6 or not status & 16:
                raise RuntimeError('FPGA fault, quarantine or reset')
            if not status & 1:
                if not status & 8:
                    raise RuntimeError('command FIFO unavailable')
                return status
            if time.monotonic() >= deadline:
                raise TimeoutError('FPGA command timed out; cold recovery required')
            time.sleep(0.0001)

    if idle() & 32 or io.read32(8):
        raise RuntimeError('FPGA epoch already used')
    io.write32(12, 3)
    idle()
    if io.read32(16) & 6 != 2:
        raise RuntimeError('replay memory unavailable or faulted')
    for number, values in enumerate(struct.iter_unpack('<8I', codes)):
        idle()
        for lane, value in enumerate(values):
            io.write32(32+lane*4, value)
        io.write32(8, number)
        io.write32(12, 1)
        idle()
        if io.read32(8) != number+1:
            raise RuntimeError('write response/count mismatch')
    io.write32(8, len(codes)//32)
    io.write32(12, 2)
    if not idle() & 32:
        raise RuntimeError('start not accepted')
    return {'samples': meta['samples'], 'codes_crc32': f'{zlib.crc32(codes):08x}',
            'start_accepted': True, 'playback_completed': False}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description='Validate received clip without FPGA access')
    parser.add_argument('clip', type=Path)
    parser.add_argument('--uio', help='Opt in to upload/start on a qualified /dev/uioN')
    parser.add_argument('--library', type=Path, default=Path('hps/librf_mmio.so'))
    args = parser.parse_args()
    meta, codes = prepare(args.clip)
    if args.uio:
        from hps.rf_uio import ReplayUIO
        with ReplayUIO(args.uio, args.library) as io:
            print(json.dumps(upload(io, meta, codes), indent=2))
    else:
        print(json.dumps(dict(metadata=meta, codes_sha256=hashlib.sha256(codes).hexdigest(),
                             codes_crc32=f'{zlib.crc32(codes):08x}', playback_started=False), indent=2))
