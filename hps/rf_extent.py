"""Bounded exact RF extents; buffers remain fixed regardless of duration."""
RF_RATE=40_000_000
MAX_RF_SAMPLES=7200*RF_RATE

def validate_samples(samples):
    if type(samples) is not int or not 0<samples<=MAX_RF_SAMPLES or samples%16:
        raise ValueError("RF extent must be positive, 16-sample aligned and at most two hours")
    return samples

def playback_samples(seconds=None,samples=None):
    if (seconds is None)==(samples is None):raise ValueError("select seconds or samples")
    if seconds is not None:
        if type(seconds) is not int or not 1<=seconds<=7200:raise ValueError("duration")
        samples=seconds*RF_RATE
    return validate_samples(samples)
