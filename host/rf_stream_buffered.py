"""Overlap bounded TCP receive/hash with native upload; configurable RAM slots.

Only the calling thread touches the hardware backend. The reader never issues
an abort concurrently with a native MMIO write. Wire protocol is unchanged.
"""
import hashlib
import queue
import socket
import threading
from host.rf_stream import ACK, HEADER, MAGIC, BANK_SAMPLES
from host.rf_transfer import exact


def receive(connection, backend, first_sample, bank_samples=BANK_SAMPLES, prefetch_chunks=2, prepare_payload=None, prefill=False):
    if type(prefetch_chunks) is not int or not 2 <= prefetch_chunks <= 16:
        raise ValueError('prefetch_chunks must be an integer from 2 to 16')
    if first_sample < 0 or first_sample % 16 or not 0 < bank_samples <= BANK_SAMPLES or bank_samples % 16:
        raise ValueError('invalid streaming configuration')
    slots = threading.Semaphore(prefetch_chunks)
    chunks = queue.Queue(maxsize=prefetch_chunks)
    stopped = threading.Event()
    errors = []
    filled = threading.Event()

    def shutdown():
        try: connection.shutdown(socket.SHUT_RDWR)
        except OSError: pass

    def read_chunks():
        sequence, sample = 0, first_sample
        try:
            while not stopped.is_set():
                while not slots.acquire(timeout=0.05):
                    if stopped.is_set(): return
                if stopped.is_set(): return
                magic, seq, first, n, length, last, digest = HEADER.unpack(exact(connection, HEADER.size))
                if (magic != MAGIC or seq != sequence or first != sample or last not in (0, 1)
                        or n <= 0 or n > bank_samples or n % 16 or (not last and n != bank_samples)
                        or length != n//4*5 or first+n >= 1 << 64):
                    raise ValueError('invalid RF stream descriptor')
                payload = exact(connection, length)
                if hashlib.sha256(payload).digest() != digest:
                    raise ValueError('RF chunk SHA-256 mismatch')
                if prepare_payload is not None:payload=prepare_payload(payload)
                chunks.put((seq, first, n, bool(last), payload))
                del payload
                if sequence+1>=prefetch_chunks or last:filled.set()
                if last: return
                sequence += 1; sample += n
        except BaseException as error:
            errors.append(error); stopped.set(); filled.set(); shutdown()

    reader = threading.Thread(target=read_chunks, name='rf-network-reader')
    reader.start()
    count, total = 0, 0
    try:
        if prefill:
            while not filled.wait(.05):
                if errors:raise errors[0]
        while True:
            if errors: raise errors[0]
            try: item = chunks.get(timeout=0.05)
            except queue.Empty: continue
            seq, first, n, last, payload = item
            bank = backend.acquire(seq, first, n, last)
            backend.seal(bank, seq, first, n, last, payload)
            if errors: raise errors[0]
            connection.sendall(ACK.pack(MAGIC, seq, 1))
            del payload, item
            slots.release()
            count += 1; total += n
            if last:
                backend.finish()
                connection.sendall(ACK.pack(MAGIC, seq, 2))
                return dict(samples=total, chunks=count, playback_completed=True)
    except BaseException:
        stopped.set(); shutdown()
        backend.abort()
        if errors: raise errors[0]
        raise
    finally:
        stopped.set()
        reader.join()
