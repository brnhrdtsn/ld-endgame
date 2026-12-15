"""Bounded LDS streaming transport. No direct hardware access or silent retries.

Receiver backend owns two FPGA banks: acquire blocks until a bank is safe to
reuse; seal returns only after actual memory write completion; finish waits for
sample delivery. A sealed ACK is NOT permission to overwrite a physical bank.
"""
import hashlib
from pathlib import Path
import struct

from host.rf_transfer import exact

MAGIC = b'EGRS\x00\x01\r\n'
BANK_SAMPLES = 2_080_000
BANK_BYTES = BANK_SAMPLES * 5 // 4
HEADER = struct.Struct('!8sQQIIB32s')  # magic, seq, first, samples, bytes, last, SHA
ACK = struct.Struct('!8sQB')


def send(connection, path, first_sample=0, samples=None, bank_samples=BANK_SAMPLES, source_first=None, window_chunks=2, trace=None):
    if type(window_chunks) is not int or not 2 <= window_chunks <= 16:
        raise ValueError('window_chunks must be an integer from 2 to 16')
    if type(first_sample) is not int or first_sample < 0 or first_sample % 16:
        raise ValueError('start must be a nonnegative 16-sample boundary')
    if not 0 < bank_samples <= BANK_SAMPLES or bank_samples % 16:
        raise ValueError('invalid chunk size')
    path = Path(path)
    size = path.stat().st_size
    if size % 5:
        raise ValueError('truncated LDS group')
    source_first = first_sample if source_first is None else source_first
    if type(source_first) is not int or source_first < 0 or source_first % 16:
        raise ValueError('source offset must be a nonnegative 16-sample boundary')
    available = size // 5 * 4 - source_first
    count = available if samples is None else samples
    if type(count) is not int or count <= 0 or count % 16 or count > available or first_sample+count >= 1 << 64:
        raise ValueError('invalid bounded sample extent')
    with path.open('rb') as source:
        source.seek(source_first//4*5)
        return send_reader(connection,source,first_sample,count,bank_samples,window_chunks,trace)


def send_reader(connection,source,first_sample,samples,bank_samples=BANK_SAMPLES,window_chunks=2,trace=None):
    if type(window_chunks) is not int or not 2<=window_chunks<=16:raise ValueError('window_chunks')
    if type(first_sample) is not int or first_sample<0 or first_sample%16:raise ValueError('first sample')
    if type(samples) is not int or samples<=0 or samples%16 or first_sample+samples>=1<<64:raise ValueError('sample extent')
    if type(bank_samples) is not int or not 0<bank_samples<=BANK_SAMPLES or bank_samples%16:raise ValueError('bank size')
    def call(op,seq,fn,*args):return trace.call(op,seq,fn,*args) if trace is not None else fn(*args)
    pending=[];sequence=0;remaining=count=samples;sample=first_sample
    while remaining or pending:
        while remaining and len(pending) < window_chunks:
            n = min(remaining, bank_samples)
            data = call('read',sequence,source.read,n//4*5)
            if len(data) != n//4*5:
                raise ValueError('source shortened during streaming')
            last = n == remaining
            header=call('hash_header',sequence,lambda:HEADER.pack(MAGIC,sequence,sample,n,len(data),last,hashlib.sha256(data).digest()))
            call('send_header',sequence,connection.sendall,header)
            call('send_payload',sequence,connection.sendall,data)
            pending.append((sequence, last))
            sample += n
            remaining -= n
            sequence += 1
        magic, seq, status = ACK.unpack(call('ack',pending[0][0],exact,connection,ACK.size))
        expected, last = pending.pop(0)
        if magic != MAGIC or seq != expected or status != 1:
            raise ValueError('invalid seal acknowledgement; do not resume this epoch')
    magic, seq, status = ACK.unpack(call('completion',sequence-1,exact,connection,ACK.size))
    if magic != MAGIC or seq != sequence-1 or status != 2:
        raise ValueError('playback completion missing')
    return dict(samples=count,chunks=sequence,playback_completed=True)


def receive(connection, backend, first_sample, bank_samples=BANK_SAMPLES):
    """Backend acquire/seal/finish/abort are required, never modeled as auto-credit."""
    if first_sample < 0 or first_sample % 16 or not 0 < bank_samples <= BANK_SAMPLES or bank_samples % 16:
        raise ValueError('invalid streaming configuration')
    sequence, sample, total = 0, first_sample, 0
    try:
        while True:
            magic, seq, first, n, length, last, digest = HEADER.unpack(exact(connection, HEADER.size))
            if (magic != MAGIC or seq != sequence or first != sample or last not in (0, 1)
                    or n <= 0 or n > bank_samples or n % 16 or (not last and n != bank_samples)
                    or length != n//4*5 or first+n >= 1 << 64):
                raise ValueError('invalid RF stream descriptor')
            # A trusted backend withholds acquisition until outstanding reads retire.
            bank = backend.acquire(seq, first, n, bool(last))
            payload = exact(connection, length)
            if hashlib.sha256(payload).digest() != digest:
                raise ValueError('RF chunk SHA-256 mismatch')
            backend.seal(bank, seq, first, n, bool(last), payload)
            connection.sendall(ACK.pack(MAGIC, seq, 1))
            total += n
            sample += n
            sequence += 1
            if last:
                backend.finish()
                connection.sendall(ACK.pack(MAGIC, seq, 2))
                return dict(samples=total, chunks=sequence, playback_completed=True)
    except BaseException:
        backend.abort()
        raise
