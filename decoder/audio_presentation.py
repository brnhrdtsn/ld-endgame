"""Executable bounded PCM scheduling contract, not an RTL FIFO or HDMI driver."""
import numpy as np


class Presentation:
    def __init__(self, capacity=4800):
        if not isinstance(capacity, int) or capacity < 1:
            raise ValueError('positive frame capacity required')
        self.capacity = capacity
        self.epoch = -1
        self.restart(0)

    def restart(self, epoch, first_frame=0):
        if (not isinstance(epoch, int) or not isinstance(first_frame, int) or
                epoch <= self.epoch or first_frame < 0):
            raise ValueError('restart requires a new epoch and nonnegative frame')
        self.epoch, self.cursor = epoch, first_frame
        self.next_input = first_frame
        self.queue = {}
        self.underruns = self.invalid = self.overflows = self.stale = 0
        self.repeats = self.dropped_fields = 0
        self.last_field = None

    def push(self, epoch, first_frame, pcm, valid):
        pcm, valid = np.asarray(pcm, float), np.asarray(valid, bool)
        if pcm.ndim != 2 or pcm.shape[1] != 2 or valid.shape != pcm.shape:
            raise ValueError('stereo frame/validity shape required')
        if np.any(valid & ~np.isfinite(pcm)):
            raise ValueError('nonfinite valid PCM')
        if epoch != self.epoch or first_frame < self.cursor:
            self.stale += len(pcm)
            return False
        if first_frame != self.next_input:
            raise ValueError('noncontiguous PCM requires explicit new epoch')
        if len(self.queue)+len(pcm) > self.capacity:
            self.overflows += 1
            return False  # atomic rejection; never overwrite unread samples
        for n, (value, good) in enumerate(zip(pcm, valid)):
            self.queue[first_frame+n] = (value.copy(), good.copy())
        self.next_input += len(pcm)
        return True

    def play(self, frames):
        if not isinstance(frames, int) or not 0 <= frames <= self.capacity:
            raise ValueError('bounded output request required')
        pcm = np.zeros((frames, 2))
        valid = np.zeros((frames, 2), bool)
        for n in range(frames):
            entry = self.queue.pop(self.cursor, None)
            if entry is None:
                self.underruns += 1
            else:
                value, good = entry
                pcm[n] = np.where(good, value, 0)
                valid[n] = good
                self.invalid += int(not good.all())
            self.cursor += 1
        return pcm, valid

    def present_video(self, epoch, field_id, media_frame):
        """Observe a display event at current audio cursor; never rewind PCM.

        field_id is a sequential field ordinal, not an RF timestamp.
        media_frame is that field's media start in 48 kHz units. Hardware must
        supply the actual selected/displayed field; decoder arrival is not enough.
        """
        if epoch != self.epoch:
            raise ValueError('stale video event')
        if self.last_field is not None:
            if field_id < self.last_field:
                raise ValueError('video timeline moved backwards')
            self.repeats += int(field_id == self.last_field)
            self.dropped_fields += max(0, field_id-self.last_field-1)
        self.last_field = field_id
        return self.cursor-media_frame  # signed sample skew, diagnostic only
