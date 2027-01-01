"""Modular FPGA core registry, safe cold-boot selector, and live zero-reboot switcher.

All ld-endgame FPGA cores share the frozen Agilex 5 SoC Shell contract
(qsys_top.sv, HPS IO Hash 2C6BA7E8..., LPDDR4 EMIF, F2SDRAM/F2H DMA, and
playback.dtbo address map), so QSPI flash and the HPS Linux image never need to
change when switching between cores (`ntsc`, `direct480`, `pal`).

Live switching (`switch_core_live`) delegates to `/opt/endgame-boot/switch-core.sh`,
which stops userspace audio/ETHADC services, unloads all four FPGA kernel modules
only after verifying hardware DMA quiescence, swaps the Linux ConfigFS fpga_manager
overlay (~2.3 s), re-verifies bridges & CSR signatures, and rebinds the drivers.
If any DMA ring is busy or quarantined, it rolls back cleanly and requests a reboot.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess

DEFAULT_CORE = "ntsc"
KNOWN_CORES = ("ntsc", "direct480", "pal", "pal_direct576", "480i")
PAL_CORES = frozenset(("pal", "pal_direct576"))
NTSC_CORES = frozenset(("ntsc", "direct480", "480i"))
CORE_METADATA: dict[str, dict[str, str]] = {
    "ntsc": {
        "label": "NTSC 720p HD (Default)",
        "summary": "1280x720p59.94 Lanczos-2 · 3D Comb + Multi-Field DOC · 2:3 IVTC + BWDIF",
    },
    "direct480": {
        "label": "NTSC Direct 480p / 480i SD",
        "summary": "27.000 MHz native 720x480p & 1440x480i passthrough for CRTs & RetroTINK-4K",
    },
    "pal": {
        "label": "PAL All-in-One (720p50 / 576p / 576i)",
        "summary": "Live-switchable 720p50, 576p50 & 576i50 · N±2 3D PAL Comb + DOC · 2:2 IVTC · Teletext",
    },
    "pal_direct576": {
        "label": "PAL Direct 576p / 576i SD",
        "summary": "27.000 MHz native 720x576p50 & 1440x576i50 passthrough for CRTs & RetroTINK-4K",
    },
}
CORE_NAME_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,31}$")
DEFAULT_FIRMWARE_DIR = Path("/lib/firmware/endgame-linux-trial-v1")
DEFAULT_CORE_FILE = Path("/var/lib/ld-endgame/fpga-core")
DEFAULT_ACTIVE_FILE = Path("/run/endgame-fpga-core")
DEFAULT_SWITCH_SCRIPT = Path("/opt/endgame-boot/switch-core.sh")

STEP_LABELS: dict[str, str] = {
    "stopping": "Stopping live audio…",
    "unloading": "Quiescing & unloading FPGA DMA drivers…",
    "programming": "Programming FPGA fabric (~2.3 s)…",
    "binding": "Rebinding DMA drivers & verifying CSRs…",
    "starting": "Restarting live audio…",
    "rollback": "Rolling back cleanly…",
}


class LiveSwitchError(RuntimeError):
    """Structured error raised when live FPGA core switching cannot proceed."""

    def __init__(self, message: str, *, busy: bool = False, reboot_required: bool = False):
        super().__init__(message)
        self.busy = bool(busy)
        self.reboot_required = bool(reboot_required)


def core_label(name: str) -> str:
    meta = CORE_METADATA.get(name)
    return meta["label"] if meta else name


def core_summary(name: str) -> str:
    meta = CORE_METADATA.get(name)
    return meta["summary"] if meta else ""


def valid_core_name(name: str) -> bool:
    return isinstance(name, str) and bool(CORE_NAME_RE.match(name))


def is_pal_core(name: str) -> bool:
    return isinstance(name, str) and (name in PAL_CORES or name.startswith("pal_"))


def is_ntsc_core(name: str) -> bool:
    return isinstance(name, str) and name in NTSC_CORES


def live_switch_available(script_path: Path = DEFAULT_SWITCH_SCRIPT) -> bool:
    p = Path(script_path)
    return p.is_file() and os.access(p, os.R_OK)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def load_sha256sums(path: Path) -> dict[str, str]:
    """Parse a sha256sum manifest mapping relative paths to 64-char hex digests."""
    entries: dict[str, str] = {}
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return entries
    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split(None, 1)
        if len(parts) != 2:
            continue
        digest = parts[0].lower()
        rel = parts[1].lstrip("*").strip()
        if len(digest) == 64 and all(c in "0123456789abcdef" for c in digest) and rel:
            entries[rel] = digest
    return entries


def discover_cores(firmware_dir: Path = DEFAULT_FIRMWARE_DIR) -> list[dict]:
    """Discover installed FPGA cores under firmware_dir (backward-compatible)."""
    fw = Path(firmware_dir)
    sums = load_sha256sums(fw / "SHA256SUMS")
    found: dict[str, dict] = {}

    cores_dir = fw / "cores"
    if cores_dir.is_dir():
        for p in sorted(cores_dir.glob("*.core.rbf")):
            if not p.is_file():
                continue
            name = p.name[:-len(".core.rbf")]
            if not valid_core_name(name):
                continue
            rel = f"cores/{p.name}"
            found[name] = {
                "name": name,
                "label": core_label(name),
                "summary": core_summary(name),
                "file": rel,
                "size": p.stat().st_size,
                "sha256_listed": rel in sums,
            }

    legacy = fw / "playback.core.rbf"
    if legacy.is_file() and DEFAULT_CORE not in found:
        found[DEFAULT_CORE] = {
            "name": DEFAULT_CORE,
            "label": core_label(DEFAULT_CORE),
            "summary": core_summary(DEFAULT_CORE),
            "file": "playback.core.rbf",
            "size": legacy.stat().st_size,
            "sha256_listed": "playback.core.rbf" in sums,
        }

    order = {name: idx for idx, name in enumerate(KNOWN_CORES)}
    return sorted(found.values(), key=lambda item: (order.get(item["name"], 999), item["name"]))


def read_selected_core(core_file: Path = DEFAULT_CORE_FILE) -> str:
    try:
        raw = Path(core_file).read_text(encoding="utf-8").strip()
    except OSError:
        return DEFAULT_CORE
    return raw if valid_core_name(raw) else DEFAULT_CORE


def read_active_core(active_file: Path = DEFAULT_ACTIVE_FILE,
                     core_file: Path = DEFAULT_CORE_FILE) -> str:
    try:
        raw = Path(active_file).read_text(encoding="utf-8").strip()
        if valid_core_name(raw):
            return raw
    except OSError:
        pass
    return DEFAULT_CORE


def validate_core_target(
    name: str,
    *,
    firmware_dir: Path = DEFAULT_FIRMWARE_DIR,
    verify_sha: bool = True,
) -> tuple[Path, str]:
    """Validate that an installed FPGA core exists and passes SHA-256 verification."""
    if not valid_core_name(name):
        raise ValueError(f"Invalid FPGA core name: {name!r}")
    fw = Path(firmware_dir)
    installed = {item["name"]: item for item in discover_cores(fw)}
    if name not in installed:
        raise ValueError(f"FPGA core {name!r} is not installed in {fw}")
    rel = installed[name]["file"]
    target = fw / rel
    if not target.is_file():
        raise FileNotFoundError(f"FPGA core bitstream missing: {target}")
    if verify_sha:
        sums = load_sha256sums(fw / "SHA256SUMS")
        expected = sums.get(rel)
        if not expected:
            raise ValueError(f"FPGA core {name!r} ({rel}) is not listed in {fw / 'SHA256SUMS'}")
        actual = sha256_file(target)
        if actual != expected:
            raise ValueError(f"SHA-256 mismatch for {rel}: expected {expected}, got {actual}")
    return target, rel


def write_selected_core(
    name: str,
    *,
    firmware_dir: Path = DEFAULT_FIRMWARE_DIR,
    core_file: Path = DEFAULT_CORE_FILE,
    verify_sha: bool = True,
) -> str:
    """Validate and atomically arm an FPGA core for the next cold boot."""
    validate_core_target(name, firmware_dir=firmware_dir, verify_sha=verify_sha)

    cf = Path(core_file)
    cf.parent.mkdir(parents=True, exist_ok=True)
    tmp = cf.with_name(f"{cf.name}.{os.getpid()}.tmp")
    try:
        with tmp.open("w", encoding="utf-8", newline="\n") as f:
            f.write(f"{name}\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, cf)
    finally:
        tmp.unlink(missing_ok=True)
    return name


def core_status(
    firmware_dir: Path = DEFAULT_FIRMWARE_DIR,
    core_file: Path = DEFAULT_CORE_FILE,
    active_file: Path = DEFAULT_ACTIVE_FILE,
    switch_script: Path = DEFAULT_SWITCH_SCRIPT,
) -> dict:
    cores = discover_cores(firmware_dir)
    selected = read_selected_core(core_file)
    active = read_active_core(active_file, core_file)
    installed = [c["name"] for c in cores]
    return {
        "active": active,
        "active_label": core_label(active),
        "is_pal": is_pal_core(active),
        "selected": selected,
        "selected_label": core_label(selected),
        "pending_reboot": selected != active,
        "live_switch_supported": live_switch_available(switch_script),
        "dual_standard_installed": any(is_pal_core(n) for n in installed) and any(is_ntsc_core(n) for n in installed),
        "installed": installed,
        "cores": cores,
    }


def switch_core_live(
    name: str,
    *,
    firmware_dir: Path = DEFAULT_FIRMWARE_DIR,
    core_file: Path = DEFAULT_CORE_FILE,
    active_file: Path = DEFAULT_ACTIVE_FILE,
    switch_script: Path = DEFAULT_SWITCH_SCRIPT,
    verify_sha: bool = True,
    on_step=None,
    timeout: float = 35.0,
) -> dict:
    """Validate and live-switch the FPGA core without rebooting Linux."""
    fw = Path(firmware_dir)
    validate_core_target(name, firmware_dir=fw, verify_sha=verify_sha)

    script = Path(switch_script)
    if not script.is_file():
        raise LiveSwitchError("Live FPGA core switching is not installed on this device.", reboot_required=True)

    proc = subprocess.Popen(
        ["/bin/sh", str(script), name],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    stdout_lines: list[str] = []
    try:
        assert proc.stdout is not None and proc.stderr is not None
        for raw_line in proc.stdout:
            line = raw_line.strip()
            if not line:
                continue
            stdout_lines.append(line)
            if line.startswith("STEP:") and on_step is not None:
                step_key = line.split(":", 1)[1].strip()
                on_step(STEP_LABELS.get(step_key, step_key))
        rc = proc.wait(timeout=timeout)
        stderr_text = proc.stderr.read().strip()
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
        raise LiveSwitchError("Timed out waiting for FPGA core switch.", reboot_required=True)

    if rc == 73:
        msg = stderr_text.replace("BUSY:", "").strip() or "Device is busy with an active RF recording or replay stream."
        raise LiveSwitchError(msg, busy=True)
    if rc == 75:
        msg = stderr_text.replace("REBOOT_REQUIRED:", "").strip() or "DMA driver could not unload cleanly; cold reboot required."
        # Still arm the core for next reboot so the fallback button is ready.
        try:
            write_selected_core(name, firmware_dir=fw, core_file=core_file, verify_sha=False)
        except OSError:
            pass
        raise LiveSwitchError(msg, reboot_required=True)
    if rc != 0:
        msg = stderr_text or f"Live FPGA core switch failed (exit {rc})."
        raise LiveSwitchError(msg, reboot_required=True)

    return core_status(fw, core_file, active_file, switch_script)


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="Inspect, select, or live-switch the ld-endgame FPGA core.")
    parser.add_argument("--firmware-dir", type=Path, default=DEFAULT_FIRMWARE_DIR)
    parser.add_argument("--core-file", type=Path, default=DEFAULT_CORE_FILE)
    parser.add_argument("--active-file", type=Path, default=DEFAULT_ACTIVE_FILE)
    parser.add_argument("--switch-script", type=Path, default=DEFAULT_SWITCH_SCRIPT)
    parser.add_argument("--select", help="Select an installed FPGA core for the next cold reboot")
    parser.add_argument("--switch", help="Live-switch to an installed FPGA core without rebooting (~3 s)")
    parser.add_argument("--json", action="store_true", help="Output JSON status")
    args = parser.parse_args(argv)

    if args.switch:
        st = switch_core_live(
            args.switch,
            firmware_dir=args.firmware_dir,
            core_file=args.core_file,
            active_file=args.active_file,
            switch_script=args.switch_script,
            on_step=(None if args.json else lambda msg: print(f"  -> {msg}", flush=True)),
        )
    else:
        if args.select:
            write_selected_core(
                args.select,
                firmware_dir=args.firmware_dir,
                core_file=args.core_file,
            )
        st = core_status(args.firmware_dir, args.core_file, args.active_file, args.switch_script)
    if args.json:
        print(json.dumps(st, indent=2))
    else:
        print(f"Active FPGA core:   {st['active']}")
        print(f"Selected FPGA core: {st['selected']}" + (" (takes effect after reboot)" if st["pending_reboot"] else ""))
        print(f"Installed cores:    {', '.join(st['installed']) or '(none)'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
