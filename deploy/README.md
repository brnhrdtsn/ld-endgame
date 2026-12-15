# Turnkey DE25-Nano Installation & Release Guide (`ld-endgame`)

This guide installs **ld-endgame** onto a stock **Terasic DE25-Nano Rev B** (`A5EB013BB23BE4SCS`) Ubuntu 22.04.3 ARM64 microSD card using prebuilt GitHub Release assets — **no Quartus Prime Pro or ARM64 kernel cross-compilation required**.

---

## Prerequisites

- **Hardware:** Terasic **DE25-Nano Rev B (B0)** + **Domesday Duplicator ADC board v3.0.2** wired to `JP1` (`GPIO_0`) per [`docs/HARDWARE_SETUP.md`](../docs/HARDWARE_SETUP.md).
- **microSD Card:** Official Terasic DE25-Nano Ubuntu 22.04.3 ARM64 image (kernel `6.12.11-gd7d192a9ddd9`).
- **Release Assets** (download from GitHub Releases and verify against `SHA256SUMS.txt`):
  - `ld-endgame-<version>-de25-qspi.jic` — QSPI flash image (flashed once per board)
  - `ld-endgame-<version>-de25-sd-bundle.tar.gz` — complete SD installer, FPGA fabric, ARM64 drivers, and decoders
  - `ld-endgame-<version>-playback.core.rbf` — standalone fabric-only update file for existing installs

---

## Step 1: Program Onboard QSPI Flash (One-Time Setup)

1. Power off the DE25-Nano and set **`SW5` to JTAG mode** (`SW5.1=OFF, SW5.2=OFF, SW5.3=OFF`).
2. Connect the onboard USB-Blaster cable to your PC and power on the board.
3. Program `ld-endgame-<version>-de25-qspi.jic` to the onboard `MT25QU128` QSPI flash using Quartus Programmer (the free standalone Quartus Prime Programmer works — full Quartus Pro is not needed).
4. Power off the board.

*(You do **not** need to reflash QSPI for future FPGA fabric updates as long as the release notes say **HPS IO Hash unchanged**.)*

---

## Step 2: Install the SD Runtime Bundle on the DE25-Nano

1. Insert the stock Terasic DE25-Nano Ubuntu 22.04.3 microSD card, connect Ethernet and HDMI, and boot the board.
2. Copy `ld-endgame-<version>-de25-sd-bundle.tar.gz` to the board over `scp` (or USB drive):
   ```sh
   scp ld-endgame-<version>-de25-sd-bundle.tar.gz root@<board-ip>:/tmp/
   ```
3. SSH into the board, extract the bundle, and run the turnkey installer:
   ```sh
   cd /tmp
   tar xzf ld-endgame-<version>-de25-sd-bundle.tar.gz
   cd ld-endgame-<version>-de25-sd-bundle
   sudo ./install.sh
   ```
   Optional flags:
   - `--enable-https` — generates a unique per-board self-signed TLS certificate in `/etc/ld-endgame/`
   - `--hostname ldendgame` — sets the system hostname (`ldendgame.local` via Avahi)
   - `--skip-boot-scr` — upgrades fabric/runtime on an existing install without touching `/dev/mmcblk0p1`
   - `--verify-only` — verifies every SHA-256 checksum without modifying disk
   - `--offline` — skips `apt-get` (requires `libqt6core6`, `libsamplerate0`, `ethtool` already installed)

   The installer automatically verifies every SHA-256 checksum, installs any missing Ubuntu 22.04 runtime packages (`libqt6core6`, `libsamplerate0`, `ethtool`), backs up the stock `boot.scr.uimg` to `boot-factory.scr.uimg`, and preserves existing `/var/lib/ld-endgame/settings.json` on upgrades.

---

## Step 3: Standalone Cold Boot

1. Shut down cleanly (never cut power or JTAG-reconfigure while DMA rings are active):
   ```sh
   sudo systemctl poweroff
   ```
2. Set **`SW5` to AS Fast / QSPI boot** (`MSEL = 001`):
   - **`SW5.1` = OFF**
   - **`SW5.2` = ON**
   - **`SW5.3` = ON**
3. Unplug USB-Blaster (optional) and power on the DE25-Nano:
   - Within ~25 s, HDMI displays **`ld-endgame`** and amber **`Booting...`** in the top-right corner.
   - Once Ethernet is up, **`Booting...`** automatically switches to your board's live cyan **`<ip>:8080`** web dashboard address.

---

## Fast Fabric-Only Upgrade (When HPS IO Hash Is Unchanged)

To update only the FPGA fabric on an already-provisioned DE25-Nano:
```sh
scp ld-endgame-<version>-playback.core.rbf root@<board-ip>:/lib/firmware/endgame-linux-trial-v1/playback.core.rbf
ssh root@<board-ip> "cd /lib/firmware/endgame-linux-trial-v1 && sha256sum playback.core.rbf > SHA256SUMS && sync && systemctl reboot"
```

---

## Factory Recovery

To return the DE25-Nano to stock Terasic factory boot:
1. Program Terasic's stock `golden_top_hps.jic` to QSPI flash.
2. Mount `/dev/mmcblk0p1` and restore `boot-factory.scr.uimg` over `boot.scr.uimg`.

---

## Maintainers: Building a Release Bundle From Source

Once you have built `playback.core.rbf` (see [`docs/HARDWARE_SETUP.md`](../docs/HARDWARE_SETUP.md)) and collected the compiled ARM64 `.ko` drivers, audio decoders, `coeff.{bin,txt}`, `playback.dtbo`, and `boot.scr.uimg` into `<arm64-dir>`:

```sh
python -m deploy.package_release \
  --version v1.0.0 \
  --arm64-dir /path/to/arm64-artifacts \
  --core-rbf /path/to/playback.core.rbf \
  --qspi-jic /path/to/ld-endgame.hps.jic \
  --out-dir tmp/release-v1.0.0
```

`package_release.py` builds a deterministic, clean `runtime.tar.gz` and SD bundle, generates `SHA256SUMS` at both bundle and release levels, and runs a fail-closed hygiene audit rejecting any `.lds`/`.ldf`/`.flac`/`.crt`/`.key`/`.pyc` files, backups, or personal paths.
