"""Modular FPGA core registry and safe cold-boot selector.

All ld-endgame FPGA cores share the frozen Agilex 5 SoC Shell contract
(qsys_top.sv, HPS IO Hash 2C6BA7E8..., LPDDR4 EMIF, F2SDRAM/F2H DMA, and
playback.dtbo address map), so QSPI flash and the HPS Linux image never need to
change when switching between cores (e.g., `ntsc`, `direct480`, or future `pal`).

FPGA core selection NEVER touches live FPGA fabric or pinned DMA rings: it writes
an atomic selector file consumed by `/lib/firmware/endgame-linux-trial-v1/load.sh`
on the next clean cold reboot before any DMA driver binds.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re

DEFAULT_CORE = "ntsc"
KNOWN_CORES = ("ntsc", "direct480", "pal", "pal_direct576", "480i")
PAL_CORES = frozenset(("pal", "pal_direct576"))
CORE_METADATA: dict[str, dict[str, str]] = {
    "ntsc": {
        "label": "NTSC 720p HD (Default)",
        "summary": "1280x720p59.94 Lanczos-2 · 2:3 IVTC + BWDIF · 4:3 / Letterbox Zoom / Squeeze",
    },
    "direct480": {
        "label": "NTSC Direct 480p / 480i SD",
        "summary": "27.000 MHz native 720x480p & 1440x480i passthrough for CRTs & RetroTINK-4K",
    },
    "pal": {
        "label": "PAL 720p50 HD",
        "summary": "1280x720p50 (74.250 MHz VIC 19) · 3D PAL Comb · 2:2 IVTC + BWDIF · Line 23 WSS",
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


def write_selected_core(
    name: str,
    *,
    firmware_dir: Path = DEFAULT_FIRMWARE_DIR,
    core_file: Path = DEFAULT_CORE_FILE,
    verify_sha: bool = True,
) -> str:
    """Validate and atomically arm an FPGA core for the next cold boot."""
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
) -> dict:
    cores = discover_cores(firmware_dir)
    selected = read_selected_core(core_file)
    active = read_active_core(active_file, core_file)
    return {
        "active": active,
        "active_label": core_label(active),
        "is_pal": is_pal_core(active),
        "selected": selected,
        "selected_label": core_label(selected),
        "pending_reboot": selected != active,
        "installed": [c["name"] for c in cores],
        "cores": cores,
    }


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="Inspect or select the boot-time ld-endgame FPGA core.")
    parser.add_argument("--firmware-dir", type=Path, default=DEFAULT_FIRMWARE_DIR)
    parser.add_argument("--core-file", type=Path, default=DEFAULT_CORE_FILE)
    parser.add_argument("--active-file", type=Path, default=DEFAULT_ACTIVE_FILE)
    parser.add_argument("--select", help="Select an installed FPGA core for the next cold reboot")
    parser.add_argument("--json", action="store_true", help="Output JSON status")
    args = parser.parse_args(argv)

    if args.select:
        write_selected_core(
            args.select,
            firmware_dir=args.firmware_dir,
            core_file=args.core_file,
        )
    st = core_status(args.firmware_dir, args.core_file, args.active_file)
    if args.json:
        print(json.dumps(st, indent=2))
    else:
        print(f"Active FPGA core:   {st['active']}")
        print(f"Selected FPGA core: {st['selected']}" + (" (takes effect after reboot)" if st["pending_reboot"] else ""))
        print(f"Installed cores:    {', '.join(st['installed']) or '(none)'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
