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
        # Seeded settings.json must match PICTURE_PRESETS["default"] so fresh installs enable Phase 1/2 PQ
        from hps.audio_web import PICTURE_PRESETS
        for k, v in PICTURE_PRESETS["default"].items():
            self.assertEqual(cfg[k], v, f"install.sh default mismatch for {k}")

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

            prefix = "ld-endgame-v1.0.0-test-de25-sd-bundle"
            with tarfile.open(artifacts["sd_bundle"], "r:gz") as tf:
                names = set(tf.getnames())
                rt_f = tf.extractfile(f"{prefix}/runtime/runtime.tar.gz")
                self.assertIsNotNone(rt_f)
                with tarfile.open(fileobj=rt_f, mode="r:gz") as rtf:
                    rt_names = set(rtf.getnames())
            self.assertIn("endgame-analog-live/coeff_pal.bin", rt_names)
            self.assertIn("endgame-ui/hps/rf_standard_detect.py", rt_names)
            self.assertIn("endgame-ui/hps/librf_std_detect.so", rt_names)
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
                f"{prefix}/scripts/switch-core.sh",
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

    def test_multi_core_registry_and_packaging_p5(self):
        from hps import fpga_core
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fw = root / "fw"
            cdir = fw / "cores"
            cdir.mkdir(parents=True)
            ntsc = cdir / "ntsc.core.rbf"
            pal = cdir / "pal.core.rbf"
            ntsc.write_bytes(b"NTSC-RBF-BYTES")
            pal.write_bytes(b"PAL-RBF-BYTES")
            (fw / "SHA256SUMS").write_text(
                f"{fpga_core.sha256_file(ntsc)}  cores/ntsc.core.rbf\n"
                f"{fpga_core.sha256_file(pal)}  cores/pal.core.rbf\n",
                encoding="utf-8",
            )
            cfile = root / "state" / "fpga-core"
            afile = root / "run" / "endgame-fpga-core"
            afile.parent.mkdir(parents=True)
            afile.write_text("ntsc\n", encoding="utf-8")

            st = fpga_core.core_status(fw, cfile, afile)
            self.assertEqual(st["installed"], ["ntsc", "pal"])
            self.assertEqual(st["active"], "ntsc")
            self.assertFalse(st["is_pal"])
            self.assertEqual(st["selected"], "ntsc")
            self.assertFalse(st["pending_reboot"])

            # Valid SHA-verified selection succeeds and sets pending_reboot=True
            fpga_core.write_selected_core("pal", firmware_dir=fw, core_file=cfile)
            st2 = fpga_core.core_status(fw, cfile, afile)
            self.assertEqual(st2["selected"], "pal")
            self.assertFalse(st2["is_pal"])
            self.assertTrue(st2["pending_reboot"])
            afile.write_text("pal\n", encoding="utf-8")
            self.assertTrue(fpga_core.core_status(fw, cfile, afile)["is_pal"])
            afile.write_text("pal_direct576\n", encoding="utf-8")
            self.assertTrue(fpga_core.core_status(fw, cfile, afile)["is_pal"])
            afile.write_text("ntsc\n", encoding="utf-8")

            # Corrupted FPGA core fails closed on SHA-256 check
            pal.write_bytes(b"TAMPERED-BYTES")
            with self.assertRaises(ValueError):
                fpga_core.write_selected_core("pal", firmware_dir=fw, core_file=cfile)

            # Uninstalled or invalid FPGA core name rejected
            with self.assertRaises(ValueError):
                fpga_core.write_selected_core("secam", firmware_dir=fw, core_file=cfile)
            with self.assertRaises(ValueError):
                fpga_core.write_selected_core("../evil", firmware_dir=fw, core_file=cfile)

            # Missing active_file defaults active to 'ntsc', not selected ('pal')
            afile.unlink()
            st_no_active = fpga_core.core_status(fw, cfile, afile)
            self.assertEqual(st_no_active["active"], "ntsc")
            self.assertEqual(st_no_active["selected"], "pal")
            self.assertTrue(st_no_active["pending_reboot"])

            # Multi-core package_release bundles firmware/cores/*.core.rbf cleanly
            arm64 = root / "arm64"
            arm64.mkdir()
            for name in pr.REQUIRED_ARM64_ARTIFACTS:
                (arm64 / name).write_bytes(b"ELF-" + name.encode("ascii"))
            d480 = cdir / "direct480.core.rbf"
            d480.write_bytes(b"DIRECT480-RBF-BYTES")
            pal.write_bytes(b"PAL-RBF-BYTES")
            artifacts = pr.package_release(
                version="v1.2.0-test",
                repo_root=REPO,
                arm64_dir=arm64,
                core_rbf=ntsc,
                extra_cores={"direct480": d480, "pal": pal},
                out_dir=root / "out",
            )
            self.assertEqual(pr.audit_tar_hygiene(artifacts["sd_bundle"]), [])
            self.assertTrue(artifacts["core_direct480_rbf"].is_file())
            self.assertIn("ld-endgame-v1.2.0-test-direct480.core.rbf", artifacts["sha256sums"].read_text(encoding="utf-8"))
            with tarfile.open(artifacts["sd_bundle"], "r:gz") as tf:
                names = set(tf.getnames())
            prefix = "ld-endgame-v1.2.0-test-de25-sd-bundle"
            self.assertIn(f"{prefix}/firmware/cores/ntsc.core.rbf", names)
            self.assertIn(f"{prefix}/firmware/cores/direct480.core.rbf", names)
            self.assertIn(f"{prefix}/firmware/cores/pal.core.rbf", names)
            self.assertIn(f"{prefix}/firmware/playback.core.rbf", names)
            self.assertIn(f"{prefix}/ethadc/rf_gap_diagnostics.py", names)
            with self.assertRaises(ValueError):
                pr.package_release(
                    version="v1.2.0-bad",
                    repo_root=REPO,
                    arm64_dir=arm64,
                    core_rbf=ntsc,
                    extra_cores={"ntsc": pal},
                    out_dir=root / "out2",
                )


if __name__ == "__main__":
    unittest.main()
