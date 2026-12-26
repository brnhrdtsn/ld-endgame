import json
import tarfile
import tempfile
import unittest
from pathlib import Path

from deploy import package_release as pr

REPO = Path(__file__).resolve().parent.parent


class DeployTests(unittest.TestCase):
    def test_deploy_boot_and_systemd_sources_clean_and_consistent(self):
        boot_cmd = (REPO / "deploy" / "boot" / "boot.cmd").read_text(encoding="utf-8")
        self.assertIn("endgame.fabric_trial=1", boot_cmd)
        self.assertIn("systemd.wants=endgame-adc.service", boot_cmd)
        self.assertIn("systemd.wants=endgame-web.service", boot_cmd)
        self.assertIn("endgame,rf-capture-dma-1.0", boot_cmd)

        dts = (REPO / "deploy" / "boot" / "playback-trial.dts").read_text(encoding="utf-8")
        self.assertIn('firmware-name = "endgame-linux-trial-v1/playback.core.rbf"', dts)

        units = list((REPO / "deploy" / "systemd").glob("*.service"))
        self.assertEqual(len(units), 5)
        for u in units:
            raw = u.read_bytes()
            self.assertNotIn(b"\r\n", raw, f"CRLF in {u.name}")

        for sh in (REPO / "deploy" / "scripts").glob("*.sh"):
            raw = sh.read_bytes()
            self.assertNotIn(b"\r\n", raw, f"CRLF in {sh.name}")
            self.assertTrue(raw.startswith(b"#!/bin/sh\n"), f"Missing shebang in {sh.name}")

        # web.sh must boot offline without waiting on DHCP and bind 0.0.0.0
        web_sh = (REPO / "deploy" / "scripts" / "web.sh").read_text(encoding="utf-8")
        self.assertNotIn("while :", web_sh)
        self.assertIn("--bind 0.0.0.0", web_sh)

        # Verify default settings.json embedded in install.sh is valid JSON
        install_txt = (REPO / "deploy" / "scripts" / "install.sh").read_text(encoding="utf-8")
        start = install_txt.index("<<'JSON'\n") + len("<<'JSON'\n")
        end = install_txt.index("\nJSON\n", start)
        cfg = json.loads(install_txt[start:end])
        self.assertEqual(cfg["version"], 1)
        self.assertEqual(cfg["preference"], "auto")
        self.assertEqual(cfg["osd"], False)

    def test_package_release_builds_clean_verified_bundle(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            arm64 = root / "arm64"
            arm64.mkdir()
            for name in pr.REQUIRED_ARM64_ARTIFACTS:
                (arm64 / name).write_bytes(b"ELF-TEST-" + name.encode("ascii"))
            core_rbf = root / "playback.core.rbf"
            core_rbf.write_bytes(b"CORE-RBF-PAYLOAD")
            qspi_jic = root / "ld-endgame.jic"
            qspi_jic.write_bytes(b"QSPI-JIC-PAYLOAD")
            out = root / "out"

            artifacts = pr.package_release(
                version="v1.0.0-test",
                repo_root=REPO,
                arm64_dir=arm64,
                core_rbf=core_rbf,
                qspi_jic=qspi_jic,
                out_dir=out,
            )
            self.assertEqual(set(artifacts), {"sd_bundle", "core_rbf", "qspi_jic", "sha256sums"})
            self.assertEqual(pr.audit_tar_hygiene(artifacts["sd_bundle"]), [])

            with tarfile.open(artifacts["sd_bundle"], "r:gz") as tf:
                names = set(tf.getnames())
            prefix = "ld-endgame-v1.0.0-test-de25-sd-bundle"
            for expected in (
                f"{prefix}/install.sh",
                f"{prefix}/SHA256SUMS",
                f"{prefix}/firmware/playback.core.rbf",
                f"{prefix}/firmware/playback.dtbo",
                f"{prefix}/boot/boot.scr.uimg",
                f"{prefix}/runtime/runtime.tar.gz",
                f"{prefix}/runtime/rf-capture.sha256",
                f"{prefix}/ethadc/rf_ethadc.py",
                f"{prefix}/ethadc/ethadc_packets.so",
                f"{prefix}/systemd/endgame-adc.service",
                f"{prefix}/scripts/prepare.sh",
                f"{prefix}/scripts/web.sh",
            ):
                self.assertIn(expected, names)

            sums_txt = artifacts["sha256sums"].read_text(encoding="utf-8")
            self.assertIn("ld-endgame-v1.0.0-test-de25-sd-bundle.tar.gz", sums_txt)
            self.assertIn("ld-endgame-v1.0.0-test-de25-qspi.jic", sums_txt)
            self.assertIn("ld-endgame-v1.0.0-test-playback.core.rbf", sums_txt)

    def test_hygiene_audit_rejects_captures_keys_and_pii(self):
        with tempfile.TemporaryDirectory() as tmp:
            bad_tar = Path(tmp) / "bad.tar.gz"
            with tarfile.open(bad_tar, "w:gz") as tf:
                pr._add_bytes_to_tar(tf, b"rf", "bundle/capture.lds", mode=0o644)
                pr._add_bytes_to_tar(tf, b"cert", "bundle/dashboard.key", mode=0o600)
                pr._add_bytes_to_tar(tf, b"host=192.168.1.150\n", "bundle/cfg.txt", mode=0o644)
            violations = pr.audit_tar_hygiene(bad_tar)
            self.assertGreaterEqual(len(violations), 3)
            joined = "\n".join(violations)
            self.assertIn("capture.lds", joined)
            self.assertIn("dashboard.key", joined)
            self.assertIn("192.168.1.150", joined)


if __name__ == "__main__":
    unittest.main()
