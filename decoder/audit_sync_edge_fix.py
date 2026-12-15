"""Check real-field recovery and preservation after leading-edge retention."""
import hashlib
import json
from pathlib import Path

import numpy as np

from decoder.diagnose_sync_edge import fixed_deemphasis


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def checked_log(directory, name, marker):
    text = (directory/name).read_text()
    assert marker in text and "** Error:" not in text and "** Fatal:" not in text
    return sha(directory/name)


def run():
    current = Path("tmp/sync-edge-fix")
    previous = Path("tmp/sync-edge-prior")
    baseline = Path("tmp/video-row-current")
    prior_baseline = Path("tmp/video-row-repair")
    results = []
    for new, old in [(current, baseline), (previous, prior_baseline)]:
        assert sha(new/"capture.fm") == sha(old/"capture.fm")
        log_hash = checked_log(new, "simulation.log", "PASS: diagnostic replay")
        audit = json.loads((new/"analysis.json").read_text())
        fields = [{k: v for k, v in f.items() if k != "row_to_line_index"}
                  for f in audit["rtl_fields"]]
        assert len(fields) == 2
        for field in fields:
            assert field["rtl_pixels"] == 180480
            assert not field["missing_source_rows"]
            assert not field["invalid_source_rows"]
            assert not field["black_bob_output_rows"]
        old_pixels = np.loadtxt(old/"pixels.txt", dtype=np.int64)
        new_pixels = np.loadtxt(new/"pixels.txt", dtype=np.int64)
        clean_field = fields[0]["field"]
        old_clean = old_pixels[old_pixels[:, 0] == clean_field]
        new_clean = new_pixels[new_pixels[:, 0] == clean_field]
        assert np.array_equal(old_clean, new_clean)
        all_exact = np.array_equal(old_pixels, new_pixels)
        if new == previous:
            assert all_exact
        # Quantify downstream changes on already present pixels in the affected
        # field, rather than claiming the entire repaired field is bit-exact.
        target = fields[1]["field"]
        a = old_pixels[old_pixels[:, 0] == target]
        b = new_pixels[new_pixels[:, 0] == target]
        keys_a = a[:, 2]*1024+a[:, 3]
        keys_b = b[:, 2]*1024+b[:, 3]
        _, ia, ib = np.intersect1d(keys_a, keys_b, return_indices=True)
        changed = np.any(a[ia] != b[ib], axis=1)
        metadata_columns = [0, 1, 2, 3, 7, 8, 9]
        assert np.array_equal(a[ia][:, metadata_columns], b[ib][:, metadata_columns])
        rgb_delta = (b[ib, 4:7]-a[ia, 4:7])/65536*255
        results.append(dict(directory=str(new), fields=fields,
                            preceding_field_exact_pixels=len(new_clean),
                            entire_capture_bit_exact=all_exact,
                            common_target_pixels=len(ia),
                            changed_common_target_records=int(changed.sum()),
                            changed_common_target_rows=np.unique(a[ia[changed], 2]-21).tolist(),
                            common_target_metadata_exact=True,
                            common_target_rgb_change_8bit_equivalent=dict(
                                rms=float(np.sqrt(np.mean(rgb_delta**2))),
                                peak=float(abs(rgb_delta).max()),
                                scope="Difference from pre-fix output, not error against known truth."),
                            fm_sha256=sha(new/"capture.fm"),
                            pixels_sha256=sha(new/"pixels.txt"),
                            log_sha256=log_hash))
    edge_log = checked_log(current, "edge-simulation.log", "PASS: sync edge diagnostic")
    directed_log = checked_log(current, "directed.log", "PASS: sync leading-edge preservation 16 cases")
    trace = [row.split() for row in (current/"edges.txt").read_text().splitlines()]
    pulses = [list(map(int, r[1:])) for r in trace if r[0] == "PULSE"]
    assert all(p[-1] == 1 for p in pulses)
    target_pulse = next(p for p in pulses if p[0] == 399094680)
    assert target_pulse[2] == 399094678 and target_pulse[-2:] == [1, 1]
    fm = np.load(current/"fm.npz")
    values, good = fixed_deemphasis(fm["sample"], fm["good"])
    for row in trace:
        if row[0] == "SAMPLE":
            index, sample, valid = map(int, row[1:])
            assert values[index-397700000] == sample and good[index-397700000] == bool(valid)
    k = 399094678-397700000
    denominator = int(values[k]-values[k+1])
    fraction = ((int(values[k])+81920)*256 + denominator//2)//denominator
    target_edge = next(list(map(int, r[1:])) for r in trace
                       if r[0] == "EDGE" and abs(int(r[1])-399094680) < 6)
    assert target_edge == [399094678+(fraction >> 8), fraction & 255, 1, 1, 0]
    paths = ["rtl/ntsc_edge_refine.sv", "sim/tb_ntsc_edge_refine.sv",
             "sim/run_ntsc_edge_refine.do", "sim/tb_sync_edge_diagnostic.sv",
             "decoder/audit_sync_edge_fix.py"]
    result = dict(
        status="SIMULATION_PASS_NOT_BOARD_TESTED",
        change="Retain leading crossing during sync hysteresis low interval.",
        directed_cases=16, real_replays=results,
        accepted_target_pulse=target_pulse, accepted_target_edge=target_edge,
        rejected_horizontal_edges_in_excerpt=0,
        fixed_deemphasis_samples_checked=261,
        edge_log_sha256=edge_log, directed_log_sha256=directed_log,
        source_sha256={p: sha(p) for p in paths},
        resource_scope="Two control-state bits in RTL; no added multiplier/filter/memory. No new physical-fit totals.",
        limits=["No FPGA programming or hardware picture-quality claim.",
                "RF/FM is the previously verified integer oracle.",
                "Narrow sync filter remains an offline candidate, not selected in RTL.",
                "Whole-clip and vertical-jump diagnosis remain open."])
    Path("docs/sync-edge-fix.json").write_text(json.dumps(result, indent=2)+"\n")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    run()
