"""Single retained RF recording, with a process lock across dashboard restarts."""
import argparse
from array import array
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import threading
import time
import uuid
import zlib

ACTIVE = {'arming', 'recording', 'exporting', 'packing'}
SAMPLES = 40_000_000

def save(path, value):
    temporary = path.with_suffix('.tmp')
    temporary.write_text(json.dumps(value) + '\n')
    os.replace(temporary, path)

def pack_file(raw, destination, expected_crc, samples=SAMPLES):
    """Independent CRC/padding check and exact four-sample/five-byte packing."""
    if raw.stat().st_size != samples * 2 or samples % 4:
        raise ValueError('Incomplete RF recording')
    crc = 0
    digest = hashlib.sha256()
    with raw.open('rb') as source, destination.open('xb') as out:
        while data := source.read(131072):
            crc = zlib.crc32(data, crc)
            values = array('H')
            values.frombytes(data)
            if sys.byteorder != 'little':
                values.byteswap()
            if max(values) > 1023:
                raise ValueError('Invalid RF sample padding')
            packed = bytearray(len(values) // 4 * 5)
            j = 0
            for a, b, c, d in zip(values[0::4], values[1::4], values[2::4], values[3::4]):
                packed[j] = a >> 2
                packed[j+1] = ((a & 3) << 6) | (b >> 4)
                packed[j+2] = ((b & 15) << 4) | (c >> 6)
                packed[j+3] = ((c & 63) << 2) | (d >> 8)
                packed[j+4] = d & 255
                j += 5
            out.write(packed)
            digest.update(packed)
        if f'{crc:08x}' != expected_crc:
            raise ValueError('RF checksum mismatch')
        out.flush()
        os.fsync(out.fileno())
    return digest.hexdigest()

class Capture:
    def __init__(self, root, client):
        self.root = Path(root).resolve()
        self.client = Path(client).resolve()
        self.root.mkdir(mode=0o700, parents=True, exist_ok=True)

    def lock(self, shared=False):
        import fcntl
        f = (self.root / 'lock').open('a+b')
        try:
            fcntl.flock(f, (fcntl.LOCK_SH if shared else fcntl.LOCK_EX) | fcntl.LOCK_NB)
            return f
        except BlockingIOError:
            f.close()
            raise ValueError('A recording or download is already in progress')

    def read(self):
        try:
            return json.loads((self.root / 'state.json').read_text())
        except FileNotFoundError:
            return dict(phase='idle')

    def job(self, identity):
        if not isinstance(identity, str) or not re.fullmatch('[0-9a-f]{32}', identity):
            raise ValueError('Invalid recording')
        p = (self.root / identity).resolve()
        if p.parent != self.root:
            raise ValueError('Invalid recording path')
        return p

    def status(self):
        state = self.read()
        # A worker keeps this lock for its entire lifetime. A stale active state
        # with an unlocked file is an interrupted job, never a ready download.
        if state['phase'] in ACTIVE:
            try:
                with self.lock():
                    state = self.read()
                    if state['phase'] in ACTIVE:
                        state.update(phase='error', message='Recording interrupted. Discard it before trying again.')
                        save(self.root / 'state.json', state)
            except ValueError:
                pass
        return dict(state, supported=self.available())

    def available(self):
        return self.client.is_file() and Path('/dev/endgame-rf-snapshot').exists()

    def start(self):
        with self.lock() as lock:
            if self.read()['phase'] != 'idle':
                raise ValueError('Download or discard the current recording first')
            if not self.available():
                raise ValueError('RF recorder is not available on this image')
            if shutil.disk_usage(self.root).free < 150_000_000:
                raise ValueError('Not enough recording space (150 MB required)')
            identity = uuid.uuid4().hex
            job = self.job(identity)
            job.mkdir(mode=0o700)
            state = dict(id=identity, phase='arming', message='Starting capture…', requested_unix=time.time())
            save(self.root / 'state.json', state)
            try:
                with (job / 'worker.log').open('xb') as log:
                    process = subprocess.Popen([sys.executable, '-m', 'hps.rf_snapshot', '--worker', identity,
                        '--root', str(self.root), '--client', str(self.client), '--lock-fd', str(lock.fileno())],
                        pass_fds=(lock.fileno(),), start_new_session=True, stdin=subprocess.DEVNULL,
                        stdout=log, stderr=log)
                    threading.Thread(target=process.wait, daemon=True).start()
            except Exception:
                state.update(phase='error', message='Could not start recording')
                save(self.root / 'state.json', state)
                raise
            return state

    def discard(self, identity):
        with self.lock():
            state = self.read()
            if state.get('id') != identity or state['phase'] in ACTIVE:
                raise ValueError('Recording cannot be discarded now')
            job = self.job(identity)
            shutil.rmtree(job)
            save(self.root / 'state.json', dict(phase='idle'))

    def download(self, identity, name):
        lock = self.lock(shared=True)
        try:
            state = self.read()
            if state.get('id') != identity or state['phase'] != 'ready' or name not in ('capture.lds', 'capture.json'):
                raise ValueError('Recording is not ready')
            return (self.job(identity) / name).open('rb'), lock
        except Exception:
            lock.close()
            raise

def worker(capture, identity, lock_fd):
    import fcntl
    os.fstat(lock_fd)  # Inherited open description holds the manager's lock.
    fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    job = capture.job(identity)
    state = capture.read()
    if state.get('id') != identity or state['phase'] != 'arming':
        raise ValueError('Worker ownership mismatch')
    process = None
    def phase(value, message):
        state.update(phase=value, message=message)
        state[value + '_unix'] = time.time()
        save(capture.root / 'state.json', state)
    try:
        with (job / 'receipt.partial.json').open('xb') as out, (job / 'capture.log').open('xb') as log:
            process = subprocess.Popen([str(capture.client), str(job / 'capture.u16.partial')],
                stdin=subprocess.DEVNULL, stdout=out, stderr=log, pass_fds=(lock_fd,))
            deadline = time.monotonic() + 240
            while process.poll() is None:
                messages = (job / 'capture.log').read_text(errors='replace')
                if 'Captured; downloading' in messages and state['phase'] in ('arming', 'recording'):
                    phase('exporting', 'Captured. Transferring the recording…')
                elif 'Recording 40000000' in messages and state['phase'] == 'arming':
                    phase('recording', 'Recording one second of RF…')
                if time.monotonic() > deadline:
                    raise TimeoutError('Recorder timed out')
                time.sleep(.05)
        if process.returncode:
            raise ValueError('Capture failed. Check that live ADC is active, then discard and retry.')
        receipt = json.loads((job / 'receipt.partial.json').read_text())
        if receipt.get('status') != 'CAPTURE_EXPORT_CRC_PASS' or receipt.get('samples') != SAMPLES or receipt.get('bytes') != SAMPLES*2:
            raise ValueError('Incomplete capture receipt')
        phase('packing', 'Checking the recording and preparing the download…')
        packer = capture.client.with_name('snapshot-pack')
        if packer.is_file():
            packed = subprocess.run([str(packer), str(job/'capture.u16.partial'),
                str(job/'capture.lds.partial'), receipt['crc32']], capture_output=True, text=True, timeout=60,
                pass_fds=(lock_fd,))
            if packed.returncode:
                raise ValueError('RF packing/checksum verification failed')
            result = json.loads(packed.stdout)
            if result != dict(status='PACKED_CRC_PASS',samples=SAMPLES,bytes=50_000_000,crc32=receipt['crc32']):
                raise ValueError('Invalid packed RF receipt')
            digest_object = hashlib.sha256()
            with (job/'capture.lds.partial').open('rb') as data:
                while block := data.read(1<<20):digest_object.update(block)
            digest = digest_object.hexdigest()
        else:
            digest = pack_file(job / 'capture.u16.partial', job / 'capture.lds.partial', receipt['crc32'])
        metadata = dict(id=identity, status='VERIFIED_RAW_RF_LDS', sample_rate=40_000_000,
            samples=SAMPLES, bytes=50_000_000, crc32=receipt['crc32'], lds_sha256=digest,
            receipt=receipt, timing=state.copy(),
            timing_note='Server-observed progress timestamps; not frame-synchronized. No pre-trigger samples.')
        (job / 'capture.json').write_text(json.dumps(metadata, indent=2) + '\n')
        (job / 'capture.lds.partial').rename(job / 'capture.lds')
        (job / 'capture.u16.partial').unlink()
        phase('ready', 'Recording verified. Ready to download (50 MB).')
    except Exception as error:
        if process is not None and process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
        phase('error', str(error))
    finally:
        os.close(lock_fd)

if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--worker', required=True)
    p.add_argument('--root', required=True)
    p.add_argument('--client', required=True)
    p.add_argument('--lock-fd', type=int, required=True)
    a = p.parse_args()
    worker(Capture(a.root, a.client), a.worker, a.lock_fd)
