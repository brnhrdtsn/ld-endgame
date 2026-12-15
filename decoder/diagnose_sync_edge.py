"""Audit the current text-intro missing-row event against actual RTL traces."""
import hashlib
import json
from pathlib import Path

import numpy as np
from scipy.signal import firwin

from decoder.ntsc_sync import recover

DEST = Path("tmp/video-row-current")
EVENT = 399094680


def fixed_deemphasis(samples, good):
    """Independent arithmetic recurrence; checked against captured RTL below."""
    output = np.zeros(len(samples), np.int64)
    valid = np.zeros(len(samples), bool)
    previous_x = previous_y = 0
    settling = 177
    for k, value in enumerate(samples):
        if not good[k]:
            previous_x = previous_y = 0
            settling = 177
            continue
        rounded = (int(value)*52086 - previous_x*42226 +
                   previous_y*121212 + 65536) >> 17
        previous_x = int(value)
        previous_y = min(8388607, max(-8388608, rounded))
        output[k] = previous_y
        valid[k] = settling == 0 and rounded == previous_y
        if settling:
            settling -= 1
    return output, valid


def run():
    reference = json.loads((DEST/"reference.json").read_text())
    base = reference["start"]
    fm = np.load(DEST/"fm.npz")
    samples, valid = fixed_deemphasis(fm["sample"], fm["good"])
    trace = [line.split() for line in (DEST/"edges.txt").read_text().splitlines()]
    captures = [list(map(int, row[1:])) for row in trace if row[0] == "SAMPLE"]
    for index, value, good in captures:
        assert samples[index-base] == value and valid[index-base] == bool(good)
    assert len(captures) == 261
    pulses = [list(map(int, row[1:])) for row in trace if row[0] == "PULSE"]
    failed = [row for row in pulses if not row[-1]]
    assert len(failed) == 1 and failed[0][0] == EVENT
    edges = [list(map(int, row[1:])) for row in trace if row[0] == "EDGE"]
    rejected = [row for row in edges if row[0] == EVENT]
    assert len(rejected) == 1 and rejected[0][2:] == [0, 1, 0]
    assert valid[1000:].all()
    # Exploratory only: an additional narrow sync branch, not a video filter.
    filtered = np.convolve(samples/4096, firwin(65, 500000, fs=40000000), "same")
    sync = recover(filtered, valid, start_sample=base)
    near = [dict(start=p.start, end=p.end, kind=p.kind) for p in sync["pulses"]
            if abs(p.start-EVENT) < 5000]
    crossings = np.flatnonzero((filtered[:-1] >= -20) & (filtered[1:] < -20)) + base
    candidate = next(p for p in near if abs(p["start"]-EVENT) < 20)
    inside = crossings[(crossings >= candidate["start"]-6) &
                       (crossings < candidate["end"])]
    assert len(inside) == 1
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    window = np.arange(EVENT-base-40, EVENT-base+221)
    fig, ax = plt.subplots(figsize=(10, 4))
    ax.plot((window+base-EVENT)/40, samples[window]/4096, label="Current sync input")
    ax.plot((window+base-EVENT)/40, filtered[window], label="Offline 0.5 MHz sync-only FIR")
    for level in (-25, -20, -15):
        ax.axhline(level, color="gray", ls=":", lw=.8)
    ax.set(xlabel=f"Microseconds relative to pulse start {EVENT}", ylabel="IRE",
           title="Extra crossing inside an otherwise accepted H-sync pulse")
    ax.legend()
    fig.tight_layout()
    fig.savefig(DEST/"sync-pulse.png")
    plt.close(fig)
    row_audit = json.loads((DEST/"analysis.json").read_text())
    fields = [{k: v for k, v in f.items() if k != "row_to_line_index"}
              for f in row_audit["rtl_fields"]]
    ld = json.loads(Path("tmp/ld-decode-run/text-vbi.json").read_text())
    # fileLoc is a decode-block read location, not exact first-equalizing timing.
    # These neighbouring fields bracket this source neighbourhood approximately.
    neighbours = [{k: f.get(k) for k in
                   ("seqNo", "fileLoc", "syncConf", "decodeFaults", "isFirstField", "dropOuts")}
                  for f in ld["fields"][535:540]]
    result = dict(
        scope="Repaired integer RF/FM -> actual post-FM RTL. Memory/HDMI excluded.",
        source_start=base, target_field=reference["target_hardware_field"],
        post_startup_invalid_fm=int((~fm["good"][1000:]).sum()),
        post_startup_invalid_deemphasis=int((~valid[1000:]).sum()),
        rtl_sample_values_checked=len(captures),
        rejected_pulse=dict(zip(("start", "end", "latest_cross", "older_cross",
                                "division_ready", "qualified"), failed[0])),
        rejected_edge=dict(zip(("index", "phase", "good", "locked", "missed"), rejected[0])),
        rtl_fields=fields, registration=row_audit["registration"],
        cancellation_and_drop_events=[e for e in row_audit["affected_region_events"]
                                      if abs(int(e.split()[1])-EVENT) < 7000],
        ld_decode_neighbouring_fields=neighbours,
        ld_alignment_limit="fileLoc read blocks only; no sample-exact inter-decoder alignment claimed.",
        sync_filter_candidate=dict(taps=65, cutoff_hz=500000, pulses=near,
                                   crossings_in_target_pulse=inside.tolist(),
                                   status="Offline local experiment only; no RTL fix."),
        limits=["One reproduced event, not every observed band or vertical jump.",
                "User reports ld-decode stable with and without dropout correction.",
                "No new fit, programming, or hardware playback."],
        hashes={str(p): hashlib.sha256(p.read_bytes()).hexdigest() for p in [
            Path(__file__), DEST/"capture.fm", DEST/"simulation.log", DEST/"edges.txt",
            DEST/"edge-simulation.log", Path("rtl/ntsc_edge_refine.sv"),
            Path("rtl/ntsc_early_coordinates.sv"),
            Path("sim/tb_sync_edge_diagnostic.sv"), Path("sim/run_sync_edge_diagnostic.do"),
            Path("tmp/ld-decode-run/package/lddecode/core.py")]})
    for name, marker in [("simulation.log", "PASS: diagnostic replay"),
                         ("edge-simulation.log", "PASS: sync edge diagnostic")]:
        text = (DEST/name).read_text()
        assert marker in text and "** Error:" not in text and "** Fatal:" not in text
    Path("docs/sync-edge-diagnostic.json").write_text(json.dumps(result, indent=2)+"\n")
    print(json.dumps(dict(rejected_pulse=result["rejected_pulse"], fields=fields), indent=2))


if __name__ == "__main__":
    run()
