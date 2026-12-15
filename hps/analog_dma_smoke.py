"""Explicit bounded board test: existing RF upload -> analog DMA -> exact oracle.
Run only on the qualified JTAG image with exclusive, initially unused endpoints.
This never releases/resets bridges, frees DMA memory, or rearms a failed epoch.
"""
import argparse
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import struct
import time
from hps.rf_stream_dma import StreamDMA
from hps.rf_stream_backend import StreamBackend

START, READY, STOP, STATUS = 0x40184140, 0x4141, 0x4142, 0x80204143

def status(fd):
    b=bytearray(32);fcntl.ioctl(fd,STATUS,b,True)
    return dict(zip(('status','frontend','source','produced','consumed','reserved','session'),struct.unpack('<6IQ',b)))

def wait_ready(fd):
    end=time.monotonic()+3
    while True:
        try: fcntl.ioctl(fd,READY);return
        except OSError as e:
            if e.errno!=errno.EAGAIN or time.monotonic()>=end:raise
        time.sleep(.001)

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--run',action='store_true',required=True)
    parser.add_argument('--fixture',type=Path,required=True)
    args=parser.parse_args();directory=args.fixture
    meta=json.loads((directory/'fixture.json').read_text())
    payload=(directory/'rf.lds').read_bytes();gold=(directory/'expected.bin').read_bytes()
    n=meta['rf_samples']
    if not 0<n<=200000 or n%16 or len(payload)!=n//4*5 or len(gold)>1024*1024:
        raise ValueError('fixture exceeds bounded test')
    for data,key in ((payload,'rf_sha256'),(gold,'expected_sha256')):
        if hashlib.sha256(data).hexdigest()!=meta[key]:raise ValueError('fixture hash mismatch')
    result={'status':'FAILED','rf_samples':n};captured=bytearray();fd=-1;backend=None
    try:
        with StreamDMA('/dev/endgame-rf-dma',directory/'librf_stream.so') as io:
            backend=StreamBackend(io,meta['origin'],timeout=3)
            fd=os.open('/dev/endgame-analog-dma',os.O_RDWR|os.O_CLOEXEC|os.O_NOFOLLOW)
            before=status(fd);result['before']=before
            if before['session'] or before['produced'] or before['consumed'] or before['status']!=4:
                raise RuntimeError('requires initially unused writer')
            fcntl.ioctl(fd,START,struct.pack('<QQQ',meta['session'],meta['epoch'],meta['origin']))
            wait_ready(fd);result['ready']=status(fd)
            print(json.dumps({'phase':'ready','analog':result['ready']}),flush=True)
            bank=backend.acquire(0,meta['origin'],n,True)
            backend.seal(bank,0,meta['origin'],n,True,payload)
            backend.finish();result['replay_status']=io.read32(4)
            end=time.monotonic()+3
            while True:
                try: block=os.read(fd,16384)
                except OSError as e:
                    if e.errno!=errno.EAGAIN or time.monotonic()>=end:raise
                    time.sleep(.001);continue
                if not block:break
                captured.extend(block)
                if len(captured)>len(gold):raise RuntimeError('excess DMA output')
            result['after']=status(fd)
            if captured!=gold:raise RuntimeError('DMA bytes differ from independent oracle')
            if result['after']['status']&264 or result['after']['produced']!=len(gold)//16384 or result['after']['consumed']!=len(gold)//16384:
                raise RuntimeError('completion counters/faults')
            result.update(status='PASS',bytes=len(captured),blocks=len(captured)//16384,common_samples=meta['common_samples'],sha256=hashlib.sha256(captured).hexdigest())
    except Exception as e:
        result['error']=repr(e)
        # Closing the RF uploader aborts an unfinished active upload. Analog STOP
        # below only asks for drain; it never resets hardware or unpins buffers.
        raise
    finally:
        if fd>=0:
            try:
                result['final_before_stop']=status(fd);fcntl.ioctl(fd,STOP)
                result['after_stop']=status(fd)
            finally:os.close(fd)
        (directory/'captured.bin').write_bytes(captured)
        (directory/'result.json').write_text(json.dumps(result,indent=2)+'\n')
        print(json.dumps(result),flush=True)

if __name__=='__main__':main()
