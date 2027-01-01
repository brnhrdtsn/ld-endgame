"""Package a clean, verified ld-endgame community release bundle for DE25-Nano Rev B.

Produces:
  - ld-endgame-<version>-de25-sd-bundle.tar.gz  (turnkey SD installer + runtime + fabric)
  - ld-endgame-<version>-playback.core.rbf      (standalone fabric upgrade file)
  - ld-endgame-<version>-de25-qspi.jic          (optional QSPI image when --qspi-jic is given)
  - SHA256SUMS.txt                              (release-wide checksums)

Enforces a fail-closed hygiene audit on both the outer bundle and nested runtime.tar.gz
so commercial RF captures, private keys, personal paths, and build clutter can never ship.
"""
from __future__ import annotations

import argparse
import hashlib
import io
import os
import re
import shutil
import stat
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

FORBIDDEN_EXTS = {
    ".lds", ".ldf", ".flac", ".ddd", ".mp4", ".mkv", ".wav", ".png", ".jpg",
    ".crt", ".key", ".pem", ".pyc", ".pyo",
}

FORBIDDEN_NAME_SUBSTRINGS = (
    "authorized_keys",
    "known_hosts",
    "backup-",
    ".before-",
    "__pycache__",
    "id_rsa",
    "id_ed25519",
    "f4fedc5de7e04afdbae90f646c453dee",
)

PII_PATTERN = re.compile(
    r"johan|bernhardtson|\bzzm\b|192\.168\.1\.150|192\.168\.1\.232|"
    r"lds-samples|C:[\\/]src|C:[\\/]Users|endgame3|E:[\\/]lds|"
    r"BEGIN [A-Z ]*PRIVATE KEY",
    re.IGNORECASE,
)

REQUIRED_ARM64_ARTIFACTS = (
    "endgame_audio_return.ko",
    "endgame_analog_dma.ko",
    "endgame_rf_capture.ko",
    "endgame_rf_dma.ko",
    "dw-axi-dmac-platform.ko",
    "librf_stream.so",
    "librf_std_detect.so",
    "rf_live_pack.so",
    "ethadc_packets.so",
    "digital-adc",
    "analog-adc",
    "ac3-adc",
    "dts-adc",
    "efm-audio-first-stream",
    "coeff.bin",
    "coeff.txt",
    "playback.dtbo",
    "boot.scr.uimg",
)

UI_HPS_PY = (
    "__init__.py",
    "adc_live_owner.py",
    "adc_video_probe.py",
    "audio_playback_owner.py",
    "audio_selection.py",
    "audio_web.py",
    "cea608_decoder.py",
    "disc_health.py",
    "ethadc_control.py",
    "fpga_core.py",
    "osd_renderer.py",
    "rf_diagnostics.py",
    "rf_eq_solver.py",
    "rf_extent.py",
    "rf_snapshot.py",
    "rf_source_owner.py",
    "rf_standard_detect.py",
    "teletext_decoder.py",
    "vbi_decoder.py",
    "video_loops.py",
    "web_assets.py",
)

EFM_HPS_PY = (
    "__init__.py",
    "audio_selected_analog_run.py",
    "efm_consumer_result.py",
    "efm_network_run.py",
    "efm_rf_network.py",
    "efm_rf_prefetch.py",
    "rf_extent.py",
    "rf_stream_backend.py",
    "rf_stream_dma.py",
)

EFM_HOST_PY = (
    "rf_stream.py",
    "rf_transfer.py",
)

RUN_ROOT_HPS_PY = (
    "rf_live_tcp.py",
    "rf_short_capture.py",
    "rf_block_encoder.py",
    "rf_gap_diagnostics.py",
)

ETHADC_HPS_PY = (
    "ethadc_control.py",
    "rf_block_encoder.py",
    "rf_ethadc.py",
    "rf_gap_diagnostics.py",
    "rf_live_tcp.py",
    "rf_short_capture.py",
)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def _normalize_lf(data: bytes) -> bytes:
    return data.replace(b"\r\n", b"\n")


def _add_file_to_tar(tf: tarfile.TarFile, src: Path, arcname: str, *, mode: int, text_lf: bool = False) -> None:
    data = src.read_bytes()
    if text_lf:
        data = _normalize_lf(data)
    info = tarfile.TarInfo(name=arcname)
    info.size = len(data)
    info.mode = mode
    info.uid = 0
    info.gid = 0
    info.uname = "root"
    info.gname = "root"
    info.mtime = 1735689600  # Deterministic timestamp (2025-01-01T00:00:00Z)
    tf.addfile(info, io.BytesIO(data))


def _add_bytes_to_tar(tf: tarfile.TarFile, data: bytes, arcname: str, *, mode: int) -> None:
    info = tarfile.TarInfo(name=arcname)
    info.size = len(data)
    info.mode = mode
    info.uid = 0
    info.gid = 0
    info.uname = "root"
    info.gname = "root"
    info.mtime = 1735689600
    tf.addfile(info, io.BytesIO(data))


def audit_tar_hygiene(tar_path: Path, *, check_nested_runtime: bool = True) -> list[str]:
    """Audit a .tar.gz archive for forbidden extensions, names, and PII/local paths."""
    violations: list[str] = []
    with tarfile.open(tar_path, "r:gz") as tf:
        for member in tf.getmembers():
            name = member.name
            lower = name.lower()
            suffix = Path(lower).suffix
            if suffix in FORBIDDEN_EXTS:
                violations.append(f"forbidden extension: {name}")
            for bad in FORBIDDEN_NAME_SUBSTRINGS:
                if bad in lower:
                    violations.append(f"forbidden name ({bad}): {name}")
            if not member.isfile():
                continue
            fobj = tf.extractfile(member)
            if fobj is None:
                continue
            raw = fobj.read()
            if check_nested_runtime and name.endswith("runtime.tar.gz"):
                with tempfile.NamedTemporaryFile(suffix=".tar.gz", delete=False) as tmp:
                    tmp.write(raw)
                    tmp_path = Path(tmp.name)
                try:
                    nested = audit_tar_hygiene(tmp_path, check_nested_runtime=False)
                    violations.extend(f"runtime.tar.gz -> {v}" for v in nested)
                finally:
                    tmp_path.unlink(missing_ok=True)
                continue
            if suffix in (".py", ".sh", ".service", ".md", ".txt", ".json", ".dts", ".cmd", ".its", ".sha256", ".uimg", ""):
                is_elf = raw.startswith(b"\x7fELF")
                if not is_elf and (b"\x00" not in raw or suffix == ".uimg"):
                    text = raw.decode("utf-8", errors="ignore")
                    m = PII_PATTERN.search(text)
                    if m:
                        violations.append(f"PII/local-path match ({m.group(0)!r}) in {name}")
                    if suffix in (".sh", ".service") and b"\r\n" in raw:
                        violations.append(f"CRLF line endings in script/unit: {name}")
    return violations


def build_runtime_tarball(repo_root: Path, arm64_dir: Path, out_path: Path) -> str:
    """Build clean /run runtime.tar.gz and return SHA-256 of endgame_rf_capture.ko."""
    rf_cap_sha = sha256_file(arm64_dir / "endgame_rf_capture.ko")
    with tarfile.open(out_path, "w:gz", compresslevel=9) as tf:
        # 1. /run/endgame-ui/hps/*.py + native RF standard detector
        for name in UI_HPS_PY:
            _add_file_to_tar(tf, repo_root / "hps" / name, f"endgame-ui/hps/{name}", mode=0o644, text_lf=True)
        _add_file_to_tar(tf, arm64_dir / "librf_std_detect.so", "endgame-ui/hps/librf_std_detect.so", mode=0o755)

        # 2. /run/endgame-efm/ (kernel modules, native libs, replay binaries, python)
        for ko in ("endgame_audio_return.ko", "endgame_analog_dma.ko", "dw-axi-dmac-platform.ko", "endgame_rf_dma.ko"):
            _add_file_to_tar(tf, arm64_dir / ko, f"endgame-efm/{ko}", mode=0o644)
        _add_file_to_tar(tf, arm64_dir / "librf_stream.so", "endgame-efm/librf_stream.so", mode=0o755)
        _add_file_to_tar(tf, arm64_dir / "efm-audio-first-stream", "endgame-efm/efm-audio-first-stream", mode=0o755)
        _add_file_to_tar(tf, arm64_dir / "efm-audio-first-stream", "endgame-efm/efm-adc-aware", mode=0o755)
        for name in EFM_HPS_PY:
            _add_file_to_tar(tf, repo_root / "hps" / name, f"endgame-efm/hps/{name}", mode=0o644, text_lf=True)
        for name in EFM_HOST_PY:
            _add_file_to_tar(tf, repo_root / "host" / name, f"endgame-efm/host/{name}", mode=0o644, text_lf=True)

        # 3. /run/endgame-analog-live/ (live ADC decoders & filter coeffs)
        for binary in ("digital-adc", "analog-adc", "ac3-adc", "dts-adc"):
            _add_file_to_tar(tf, arm64_dir / binary, f"endgame-analog-live/{binary}", mode=0o755)
        _add_file_to_tar(tf, arm64_dir / "coeff.bin", "endgame-analog-live/coeff.bin", mode=0o644)
        pal_coeff = arm64_dir / "coeff_pal.bin"
        if not pal_coeff.is_file():
            pal_coeff = repo_root / "fpga" / "data" / "coeff_pal.bin"
        if pal_coeff.is_file():
            _add_file_to_tar(tf, pal_coeff, "endgame-analog-live/coeff_pal.bin", mode=0o644)
        _add_file_to_tar(tf, arm64_dir / "coeff.txt", "endgame-analog-live/coeff.txt", mode=0o644, text_lf=True)

        # 4. /run/ RF capture module + live TCP capture helpers (used by host/record_rf.py)
        _add_file_to_tar(tf, arm64_dir / "endgame_rf_capture.ko", "endgame_rf_capture.ko", mode=0o644)
        _add_file_to_tar(tf, arm64_dir / "rf_live_pack.so", "rf_live_pack.so", mode=0o755)
        for name in RUN_ROOT_HPS_PY:
            _add_file_to_tar(tf, repo_root / "hps" / name, name, mode=0o644, text_lf=True)
        _add_file_to_tar(tf, repo_root / "host" / "rf_capture_wire.py", "rf_capture_wire.py", mode=0o644, text_lf=True)
        _add_file_to_tar(
            tf, repo_root / "deploy" / "scripts" / "rf_gui_stream.sh",
            "rf_gui_stream.sh", mode=0o755, text_lf=True,
        )
    return rf_cap_sha


def package_release(
    *,
    version: str,
    repo_root: Path,
    arm64_dir: Path,
    core_rbf: Path,
    out_dir: Path,
    qspi_jic: Path | None = None,
    extra_cores: dict[str, Path] | None = None,
) -> dict[str, Path]:
    missing = [name for name in REQUIRED_ARM64_ARTIFACTS if not (arm64_dir / name).is_file()]
    if missing:
        raise FileNotFoundError(f"Missing required ARM64 artifacts in {arm64_dir}: {missing}")
    if not core_rbf.is_file():
        raise FileNotFoundError(f"Missing playback.core.rbf: {core_rbf}")
    if qspi_jic is not None and not qspi_jic.is_file():
        raise FileNotFoundError(f"Missing QSPI JIC: {qspi_jic}")
    if extra_cores:
        for cname, crbf in extra_cores.items():
            if not re.match(r"^[a-z0-9][a-z0-9_-]{0,31}$", cname):
                raise ValueError(f"Invalid FPGA core name: {cname!r}")
            if cname == "ntsc":
                raise ValueError("Default 'ntsc' FPGA core is supplied via --core-rbf; do not pass --fpga-core ntsc=...")
            if not Path(crbf).is_file():
                raise FileNotFoundError(f"Missing FPGA core RBF for {cname!r}: {crbf}")

    out_dir.mkdir(parents=True, exist_ok=True)
    bundle_prefix = f"ld-endgame-{version}-de25-sd-bundle"

    with tempfile.TemporaryDirectory() as tmp:
        stage = Path(tmp) / bundle_prefix
        for sub in ("firmware", "boot", "runtime", "ethadc", "systemd", "scripts"):
            (stage / sub).mkdir(parents=True, exist_ok=True)

        # Build clean runtime.tar.gz
        runtime_tgz = stage / "runtime" / "runtime.tar.gz"
        rf_cap_sha = build_runtime_tarball(repo_root, arm64_dir, runtime_tgz)
        (stage / "runtime" / "rf-capture.sha256").write_text(
            f"{rf_cap_sha}  /run/endgame_rf_capture.ko\n", encoding="utf-8", newline="\n"
        )

        # Firmware & boot files
        shutil.copy2(core_rbf, stage / "firmware" / "playback.core.rbf")
        if extra_cores:
            cores_dir = stage / "firmware" / "cores"
            cores_dir.mkdir(parents=True, exist_ok=True)
            shutil.copy2(core_rbf, cores_dir / "ntsc.core.rbf")
            for cname, crbf in sorted(extra_cores.items()):
                shutil.copy2(crbf, cores_dir / f"{cname}.core.rbf")
        shutil.copy2(arm64_dir / "playback.dtbo", stage / "firmware" / "playback.dtbo")
        shutil.copy2(arm64_dir / "boot.scr.uimg", stage / "boot" / "boot.scr.uimg")

        # ETHADC sender files
        for name in ETHADC_HPS_PY:
            (stage / "ethadc" / name).write_bytes(_normalize_lf((repo_root / "hps" / name).read_bytes()))
        (stage / "ethadc" / "rf_capture_wire.py").write_bytes(
            _normalize_lf((repo_root / "host" / "rf_capture_wire.py").read_bytes())
        )
        shutil.copy2(arm64_dir / "rf_live_pack.so", stage / "ethadc" / "rf_live_pack.so")
        shutil.copy2(arm64_dir / "ethadc_packets.so", stage / "ethadc" / "ethadc_packets.so")

        # Systemd units
        for unit in sorted((repo_root / "deploy" / "systemd").glob("*.service")):
            (stage / "systemd" / unit.name).write_bytes(_normalize_lf(unit.read_bytes()))

        # Scripts & README
        for script_name in ("load.sh", "prepare.sh", "bind-rf.sh", "switch-core.sh", "web.sh", "certificate.py"):
            src = repo_root / "deploy" / "scripts" / script_name
            (stage / "scripts" / script_name).write_bytes(_normalize_lf(src.read_bytes()))
        (stage / "install.sh").write_bytes(
            _normalize_lf((repo_root / "deploy" / "scripts" / "install.sh").read_bytes())
        )
        (stage / "README.md").write_bytes(_normalize_lf((repo_root / "deploy" / "README.md").read_bytes()))
        (stage / "LICENSE").write_bytes(_normalize_lf((repo_root / "LICENSE").read_bytes()))
        (stage / "THIRD_PARTY_NOTICES.md").write_bytes(
            _normalize_lf((repo_root / "THIRD_PARTY_NOTICES.md").read_bytes())
        )

        # Generate internal bundle SHA256SUMS (all files except SHA256SUMS itself)
        sums_lines: list[str] = []
        for f in sorted(p for p in stage.rglob("*") if p.is_file()):
            rel = f.relative_to(stage).as_posix()
            sums_lines.append(f"{sha256_file(f)}  {rel}")
        (stage / "SHA256SUMS").write_text("\n".join(sums_lines) + "\n", encoding="utf-8", newline="\n")

        # Pack outer release SD bundle tarball with clean Unix permissions
        bundle_tgz = out_dir / f"{bundle_prefix}.tar.gz"
        with tarfile.open(bundle_tgz, "w:gz", compresslevel=9) as tf:
            for f in sorted(p for p in stage.rglob("*") if p.is_file()):
                rel = f.relative_to(stage).as_posix()
                is_exec = rel.endswith(".sh") or rel.endswith(".so")
                _add_file_to_tar(
                    tf, f, f"{bundle_prefix}/{rel}",
                    mode=0o755 if is_exec else 0o644,
                    text_lf=False,
                )

    # Fail-closed hygiene audit
    violations = audit_tar_hygiene(bundle_tgz, check_nested_runtime=True)
    if violations:
        bundle_tgz.unlink(missing_ok=True)
        raise RuntimeError("Release hygiene audit FAILED:\n  - " + "\n  - ".join(violations))

    # Standalone fabric upgrade file(s) + optional QSPI image
    out_rbf = out_dir / f"ld-endgame-{version}-playback.core.rbf"
    shutil.copy2(core_rbf, out_rbf)
    artifacts: dict[str, Path] = {
        "sd_bundle": bundle_tgz,
        "core_rbf": out_rbf,
    }
    if extra_cores:
        for cname, crbf in sorted(extra_cores.items()):
            out_crbf = out_dir / f"ld-endgame-{version}-{cname}.core.rbf"
            shutil.copy2(crbf, out_crbf)
            artifacts[f"core_{cname}_rbf"] = out_crbf
    if qspi_jic is not None:
        out_jic = out_dir / f"ld-endgame-{version}-de25-qspi.jic"
        shutil.copy2(qspi_jic, out_jic)
        artifacts["qspi_jic"] = out_jic

    # Top-level release SHA256SUMS.txt
    top_sums = []
    for key in sorted(artifacts):
        p = artifacts[key]
        top_sums.append(f"{sha256_file(p)}  {p.name}")
    sums_txt = out_dir / "SHA256SUMS.txt"
    sums_txt.write_text("\n".join(top_sums) + "\n", encoding="utf-8", newline="\n")
    artifacts["sha256sums"] = sums_txt
    return artifacts


def main(argv=None) -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--version", required=True, help="Release version tag (e.g. v1.0.0)")
    parser.add_argument("--arm64-dir", required=True, type=Path,
                        help="Directory containing compiled ARM64 .ko modules, audio decoders, .so libs, coeff.*, playback.dtbo, boot.scr.uimg")
    parser.add_argument("--core-rbf", required=True, type=Path, help="Path to verified playback.core.rbf")
    parser.add_argument("--qspi-jic", type=Path, default=None, help="Optional path to ld-endgame QSPI .jic image")
    parser.add_argument("--fpga-core", action="append", default=[], metavar="NAME=PATH",
                        help="Optional additional FPGA core .core.rbf (e.g. direct480=/path/to/direct480.core.rbf)")
    parser.add_argument("--out-dir", required=True, type=Path, help="Destination directory for release assets")
    args = parser.parse_args(argv)

    extra_cores: dict[str, Path] = {}
    for spec in args.fpga_core:
        if "=" not in spec:
            parser.error(f"--fpga-core expects NAME=PATH, got {spec!r}")
        cname, cpath = spec.split("=", 1)
        extra_cores[cname.strip()] = Path(cpath.strip())

    artifacts = package_release(
        version=args.version,
        repo_root=ROOT,
        arm64_dir=args.arm64_dir,
        core_rbf=args.core_rbf,
        out_dir=args.out_dir,
        qspi_jic=args.qspi_jic,
        extra_cores=extra_cores or None,
    )
    print("Release packaged and hygiene-audited cleanly:")
    for key, path in artifacts.items():
        print(f"  {key:12s}: {path.name} ({path.stat().st_size / 1048576:.2f} MiB)")


if __name__ == "__main__":
    main()
