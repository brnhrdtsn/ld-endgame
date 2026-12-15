"""Sample HPS CPU counters and decoder progress during a timed RF capture."""
import argparse
import json
import os
from pathlib import Path
import time


def sample():
    stamp = time.monotonic_ns()
    cpus = {}
    for line in Path("/proc/stat").read_text().splitlines():
        key, *fields = line.split()
        if key.startswith("cpu") and key[3:].isdigit():
            # Guest time is already included in user/nice.
            counts = list(map(int, fields[:8]))
            cpus[key] = [sum(counts), counts[3] + counts[4]]
    threads = {}
    for proc in Path("/proc").glob("[0-9]*"):
        try:
            cmd = (proc / "cmdline").read_bytes().split(b"\0")[:2]
            role = next((role for role in ("efm-adc-aware", "rf_live_tcp.py")
                         if any(arg.rsplit(b"/", 1)[-1] == role.encode() for arg in cmd)), None)
            if role:
                for stat in (proc / "task").glob("*/stat"):
                    try:
                        fields = stat.read_text().rsplit(")", 1)[1].split()
                    except (FileNotFoundError, ProcessLookupError):
                        continue
                    threads[f"{role}/{stat.parent.name}"] = [
                        int(fields[11]) + int(fields[12]), int(fields[36])]
        except (FileNotFoundError, ProcessLookupError):
            continue
    with Path("/run/endgame-efm/adc.consumer.log").open("rb") as log:
        log.seek(max(0, os.fstat(log.fileno()).st_size - 4096))
        progress = next((line.decode() for line in reversed(log.read().splitlines())
                         if line.startswith(b"audio_progress ")), None)
    return dict(ns=stamp, cpus=cpus, threads=threads, audio=progress)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("seconds", type=int, choices=range(1, 91))
    seconds = parser.parse_args().seconds
    os.nice(10)
    rows = [sample()]
    print("READY", flush=True)
    start = time.monotonic()
    for offset in range(2, seconds + 1, 2):
        time.sleep(max(0, start + offset - time.monotonic()))
        rows.append(sample())
    print(json.dumps(dict(clock_ticks=os.sysconf("SC_CLK_TCK"), rows=rows)))
