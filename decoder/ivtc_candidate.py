"""Conservative experimental 3:2 field matcher; no HDMI or board side effects.

The detector consumes field-rate statistics. Film emission is two frames per
five fields; presenting those frames uniformly is a separate buffered scheduler.
"""
from dataclasses import dataclass
import numpy as np


@dataclass
class Decision:
    locked: bool = False
    use_next: bool = False
    film_emit: bool = False
    phase: int = 0


class Cadence:
    """15-field evidence window, immediate per-match rejection, static holdover."""
    def __init__(self):
        self.clear()

    def clear(self):
        self.repeats = self.moving = self.age = self.phase = 0
        self.locked = False

    def step(self, repeat, moving, previous_good, next_good, valid=True):
        if not valid or (repeat and moving):
            self.clear()
            return Decision()
        self.repeats = ((self.repeats << 1) | int(repeat)) & 32767
        self.moving = ((self.moving << 1) | int(moving)) & 32767
        self.age = min(15, self.age + 1)
        if self.locked:
            self.phase = (self.phase + 1) % 5
            if self.phase == 4 and moving:
                self.locked = False
        elif self.age == 15:
            matches = []
            for offset in range(5):
                mask = sum(1 << k for k in range(offset, 15, 5))
                # Every repeat marker must agree; require motion in each cycle.
                motion_evidence = all(((self.moving >> (5*j)) & 31).bit_count() >= 2 for j in range(3))
                if self.repeats == mask and not self.moving & mask and motion_evidence:
                    matches.append((4 + offset) % 5)
            if len(matches) == 1:
                self.phase = matches[0]
                self.locked = True
        use_next = self.phase in (1, 3)
        if self.locked and not (next_good if use_next else previous_good):
            # Do not re-lock from evidence that straddles a rejected weave.
            self.clear()
        return Decision(self.locked, use_next if self.locked else False,
                        self.locked and use_next, self.phase if self.locked else 0)


def luma(rgb):
    x = rgb.astype(np.int32)
    return ((x[..., 0] + 2*x[..., 1] + x[..., 2] + 2) >> 2).astype(np.int16)


def tile_peak(mask, tile_y=16, tile_x=16):
    h, w = mask.shape
    padded = np.pad(mask, ((0, (-h) % tile_y), (0, (-w) % tile_x)))
    return int(padded.reshape(padded.shape[0]//tile_y, tile_y,
                              padded.shape[1]//tile_x, tile_x).sum(axis=(1, 3)).max())


def repeat_score(a, b):
    # Local change protects a small moving object from a static-background mean.
    # A small horizontal filter is used ONLY for detection, never output pixels.
    def detection_luma(rgb):
        y=luma(rgb).astype(np.int32)
        p=np.pad(y,((0,0),(1,1)),mode='edge')
        return (p[:,:-2]+2*y+p[:,2:]+2)>>2
    return tile_peak(np.abs(detection_luma(a)-detection_luma(b)) > 8)


def weave(a, b, parity):
    out = np.empty((2*a.shape[0], a.shape[1], 3), np.uint8)
    out[parity::2] = a
    out[1-parity::2] = b
    return out


def comb_score(frame):
    # Five-line vertical test plus persistence across three adjacent lines.
    # Uses RGB to include motion with little luma contrast; no output filtering.
    x = frame.astype(np.int32)
    a2, a, b, c, c2 = x[:-4], x[1:-3], x[2:-2], x[3:-1], x[4:]
    d1, d2 = b-a, b-c
    peaks = ((d1 > 9) & (d2 > 9)) | ((d1 < -9) & (d2 < -9))
    mask = np.any(peaks & (np.abs(a2+4*b+c2-3*(a+c)) > 54), axis=2)
    persistent = mask[:-2] & mask[1:-1] & mask[2:]
    return tile_peak(persistent)


def crt(field, parity):
    """Exact integer LUT beam arithmetic used by the current CRT pixel stage."""
    from pathlib import Path
    p = Path(__file__).resolve().parents[1]/'experiments/crt-field'
    dec = np.array([int(v, 16) for v in (p/'crt_decode.hex').read_text().split()], np.uint16)
    enc = np.array([int(v, 16) for v in (p/'crt_encode.hex').read_text().split()], np.uint8)
    out = np.empty((2*len(field), field.shape[1], 3), np.uint8)
    out[parity::2] = field
    neighbour = np.maximum(0, np.arange(len(field))-1) if parity else np.minimum(len(field)-1, np.arange(len(field))+1)
    out[1-parity::2] = enc[((dec[field].astype(np.uint32)+dec[field[neighbour]])*7+8) >> 4]
    return out


def analyze(fields, parity, timestamps=None, complete=None):
    count = len(fields)
    if timestamps is None: timestamps = np.arange(count)*667333
    if complete is None: complete = np.ones(count, bool)
    cadence = Cadence();records=[];outputs=[];film=[]
    for n in range(2, count):
        p, q = n-1, n-2
        valid = bool(all(complete[q:n+1]) and parity[q] == parity[n] and parity[p] != parity[n]
                     and all(600000 <= int(timestamps[j])-int(timestamps[j-1]) <= 735000 for j in (p, n)))
        prev = weave(fields[p], fields[q], int(parity[p]))
        nxt = weave(fields[p], fields[n], int(parity[p]))
        repeat = repeat_score(fields[n], fields[q])
        pc, nc = comb_score(prev), comb_score(nxt)
        decision = cadence.step(repeat <= 16, repeat >= 48, pc <= 24, nc <= 24, valid)
        result = (nxt if decision.use_next else prev) if decision.locked else crt(fields[p], int(parity[p]))
        outputs.append(result)
        if decision.film_emit: film.append(result)
        records.append(dict(field=n,center=p,partner=n if decision.use_next else q,
                            repeat_score=repeat,previous_comb=pc,next_comb=nc,valid=valid,
                            **decision.__dict__))
    return records, np.asarray(outputs), np.asarray(film)


def load_native(directory):
    from pathlib import Path
    d=Path(directory);meta=np.loadtxt(d/'native-lines.txt',dtype=np.int64,ndmin=2)
    raw=np.fromfile(d/'native.bin',np.uint8).reshape(-1,752,4)
    assert len(meta)==len(raw)
    fields=[];parity=[];timestamps=[];complete=[]
    for stamp in np.unique(meta[:,0]):
        m=meta[meta[:,0]==stamp];a=raw[meta[:,0]==stamp]
        assert len(set(m[:,1]))==1
        f=np.zeros((240,720,3),np.uint8);good=np.zeros((240,720),bool)
        for row,data in zip(m,a):
            y=int(row[2]);assert 0<=y<240
            f[y]=data[16:736,1:];good[y]=(data[16:736,0]&2)!=0
        fields.append(f);parity.append(int(m[0,1]));timestamps.append(int(stamp))
        complete.append(bool(len(m)==240 and len(np.unique(m[:,2]))==240 and good.all()))
    return np.asarray(fields),np.asarray(parity),np.asarray(timestamps),np.asarray(complete)
