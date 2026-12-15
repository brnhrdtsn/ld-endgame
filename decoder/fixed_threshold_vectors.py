"""Low-threshold FM vectors with real RF plus gaps and dropouts; no source edits."""
from pathlib import Path
import numpy as np
from decoder.rf_conditioning import read_lds, condition
from decoder.fixed_video_fm import demodulate, demodulate_centered_q4


def run():
    dest=Path('tmp/video-fm')
    rf=read_lds('tmp/ninja-stream/ninja-60s.lds',39900000,32768)
    rf[12000:13000]=512
    good=np.ones(len(rf),bool);good[17000]=False
    guarded=good.copy();guarded[20000]=False
    indices=np.arange(len(rf),dtype=np.uint64)+np.uint64((1<<63)-16384)
    indices[20000:]+=128
    result=demodulate(rf,guarded,power_min=1507052)
    with (dest/'low.txt').open('w') as f:
        for x,g,i in zip(rf,good,indices):f.write(f'{x} {int(g)} {int(i):016x}\n')
    with (dest/'low.expected').open('w') as f:
        for x,g,i in zip(result['sample'],result['good'],indices[96:]-np.uint64(96)):
            f.write(f'{x} {int(g)} {int(i):016x}\n')

    raw=read_lds('tmp/ninja-stream/ninja-60s.lds',39900000,32816)
    raw[12000:13000]=512
    conditioned=condition(raw)
    good=conditioned['good'];good[17000]=False
    guarded=good.copy();guarded[20000]=False
    result=demodulate_centered_q4(conditioned['sample'],guarded,power_min=1507052)
    with (dest/'low-q4.txt').open('w') as f:
        for x,g,i in zip(conditioned['sample'],good,indices):f.write(f'{x} {int(g)} {int(i):016x}\n')
    with (dest/'low-q4.expected').open('w') as f:
        for x,g,i in zip(result['sample'],result['good'],indices[96:]-np.uint64(96)):
            f.write(f'{x} {int(g)} {int(i):016x}\n')


if __name__=='__main__':run()
