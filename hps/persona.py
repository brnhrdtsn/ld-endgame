"""Multi-persona FPGA bitstream registry and safe cold-boot selector.

All ld-endgame personas share the frozen Agilex 5 SoC Shell contract
(qsys_top.sv, HPS IO Hash 2C6BA7E8..., LPDDR4 EMIF, F2SDRAM/F2H DMA, and
playback.dtbo address map), so QSPI flash and the HPS Linux image never need to
change when switching between bitstreams (e.g., `ntsc`, future `pal`, or
`480i` passthrough).

Persona selection NEVER touches live FPGA fabric or pinned DMA rings: it writes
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

DEFAULT_PERSONA = "ntsc"
KNOWN_PERSONAS = ("ntsc", "pal", "480i")
PERSONA_NAME_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,31}$")
DEFAULT_FIRMWARE_DIR = Path("/lib/firmware/endgame-linux-trial-v1")
DEFAULT_PERSONA_FILE = Path("/var/lib/ld-endgame/persona")
DEFAULT_ACTIVE_FILE = Path("/run/endgame-persona")


def valid_persona_name(name: str) -> bool:
    return isinstance(name, str) and bool(PERSONA_NAME_RE.match(name))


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


def discover_personas(firmware_dir: Path = DEFAULT_FIRMWARE_DIR) -> list[dict]:
    """Discover installed FPGA personas under firmware_dir (backward-compatible)."""
    fw = Path(firmware_dir)
    sums = load_sha256sums(fw / "SHA256SUMS")
    found: dict[str, dict] = {}

    personas_dir = fw / "personas"
    if personas_dir.is_dir():
        for p in sorted(personas_dir.glob("*.core.rbf")):
            if not p.is_file():
                continue
            name = p.name[:-len(".core.rbf")]
            if not valid_persona_name(name):
                continue
            rel = f"personas/{p.name}"
            found[name] = {
                "name": name,
                "file": rel,
                "size": p.stat().st_size,
                "sha256_listed": rel in sums,
            }

    legacy = fw / "playback.core.rbf"
    if legacy.is_file() and DEFAULT_PERSONA not in found:
        found[DEFAULT_PERSONA] = {
            "name": DEFAULT_PERSONA,
            "file": "playback.core.rbf",
            "size": legacy.stat().st_size,
            "sha256_listed": "playback.core.rbf" in sums,
        }

    order = {name: idx for idx, name in enumerate(KNOWN_PERSONAS)}
    return sorted(found.values(), key=lambda item: (order.get(item["name"], 999), item["name"]))


def read_selected_persona(persona_file: Path = DEFAULT_PERSONA_FILE) -> str:
    try:
        raw = Path(persona_file).read_text(encoding="utf-8").strip()
    except OSError:
        return DEFAULT_PERSONA
    return raw if valid_persona_name(raw) else DEFAULT_PERSONA


def read_active_persona(active_file: Path = DEFAULT_ACTIVE_FILE,
                        persona_file: Path = DEFAULT_PERSONA_FILE) -> str:
    try:
        raw = Path(active_file).read_text(encoding="utf-8").strip()
        if valid_persona_name(raw):
            return raw
    except OSError:
        pass
    return read_selected_persona(persona_file)


def write_selected_persona(
    name: str,
    *,
    firmware_dir: Path = DEFAULT_FIRMWARE_DIR,
    persona_file: Path = DEFAULT_PERSONA_FILE,
    verify_sha: bool = True,
) -> str:
    """Validate and atomically arm a persona for the next cold boot."""
    if not valid_persona_name(name):
        raise ValueError(f"Invalid persona name: {name!r}")
    fw = Path(firmware_dir)
    installed = {item["name"]: item for item in discover_personas(fw)}
    if name not in installed:
        raise ValueError(f"Persona {name!r} is not installed in {fw}")
    rel = installed[name]["file"]
    target = fw / rel
    if not target.is_file():
        raise FileNotFoundError(f"Persona bitstream missing: {target}")
    if verify_sha:
        sums = load_sha256sums(fw / "SHA256SUMS")
        expected = sums.get(rel)
        if not expected:
            raise ValueError(f"Persona {name!r} ({rel}) is not listed in {fw / 'SHA256SUMS'}")
        actual = sha256_file(target)
        if actual != expected:
            raise ValueError(f"SHA-256 mismatch for {rel}: expected {expected}, got {actual}")

    pf = Path(persona_file)
    pf.parent.mkdir(parents=True, exist_ok=True)
    tmp = pf.with_name(f"{pf.name}.{os.getpid()}.tmp")
    try:
        with tmp.open("w", encoding="utf-8", newline="\n") as f:
            f.write(f"{name}\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, pf)
    finally:
        tmp.unlink(missing_ok=True)
    return name


def persona_status(
    firmware_dir: Path = DEFAULT_FIRMWARE_DIR,
    persona_file: Path = DEFAULT_PERSONA_FILE,
    active_file: Path = DEFAULT_ACTIVE_FILE,
) -> dict:
    personas = discover_personas(firmware_dir)
    selected = read_selected_persona(persona_file)
    active = read_active_persona(active_file, persona_file)
    return {
        "active": active,
        "selected": selected,
        "pending_reboot": selected != active,
        "installed": [p["name"] for p in personas],
        "personas": personas,
    }


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="Inspect or select the boot-time ld-endgame FPGA persona.")
    parser.add_argument("--firmware-dir", type=Path, default=DEFAULT_FIRMWARE_DIR)
    parser.add_argument("--persona-file", type=Path, default=DEFAULT_PERSONA_FILE)
    parser.add_argument("--active-file", type=Path, default=DEFAULT_ACTIVE_FILE)
    parser.add_argument("--select", help="Select an installed persona for the next cold reboot")
    parser.add_argument("--json", action="store_true", help="Output JSON status")
    args = parser.parse_args(argv)

    if args.select:
        write_selected_persona(
            args.select,
            firmware_dir=args.firmware_dir,
            persona_file=args.persona_file,
        )
    st = persona_status(args.firmware_dir, args.persona_file, args.active_file)
    if args.json:
        print(json.dumps(st, indent=2))
    else:
        print(f"Active persona:   {st['active']}")
        print(f"Selected persona: {st['selected']}" + (" (takes effect after reboot)" if st["pending_reboot"] else ""))
        print(f"Installed:        {', '.join(st['installed']) or '(none)'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
