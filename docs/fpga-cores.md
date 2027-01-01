# Modular FPGA Cores & Frozen SoC Shell Contract

> **Why separate FPGA cores instead of stuffing every TV standard and output raster into one image?**
> The Agilex 5 `A5EB013BB23BE4SCS` fabric is at **94% ALMs / 91% M20K** for the full NTSC 3D comb + multi-field DOC + Phase 2 PQ + 2:3 IVTC + Direct720 pipeline. Keeping each video standard / raster pipeline as its own clean, timing-closed `.core.rbf` bitstream gives every FPGA core the full 46,800 ALMs, 358 M20Ks, and 188 DSPs without sacrificing picture quality.

## 1. Frozen SoC Shell Contract

Because `ld-endgame` boots HPS-first from QSPI flash (`*.hps.rbf` / `.jic`) and loads the FPGA core fabric from Linux via `fpga_manager` (`playback.dtbo` + `playback.core.rbf`), **every FPGA core `.core.rbf` MUST preserve the exact SoC Shell contract** so QSPI flash and the HPS Linux SD image never need to change:

| Contract Surface | Frozen Requirement | Verification Gate |
|---|---|---|
| **Device & HPS IO Hash** | `A5EB013BB23BE4SCS`, HPS IO Hash `2C6BA7E8C20329D626BCDDC6204E6720BA22DE4069CB722CB794C0B9EFA5E3EC` | Checked in `quartus_pfg` / signoff report |
| **SoC Shell RTL** | `fpga/rtl/qsys_top.sv` (`hps`, `emif_io96b_lpddr4_0`, `axil_driver_calibration`, `f2h_axi_bridge`, `f2sdram_axi_bridge`, `lwh2f_axi_bridge`) | Unchanged pinout, DQ swizzle, clocks |
| **Clocks** | `155 MHz` LPDDR4 EMIF, `80/240/100 MHz` `core_pll`, `11.289/12.288 MHz` audio PLLs, `pixel_pll` (core-specific pixel clock allowed, e.g. `74.167 MHz` 720p59.94, `74.25 MHz` 720p50, or `27.0 MHz` 480p/480i/576p/576i) | `0.000 ns` TNS across all domains |
| **Device Tree Overlay (`playback.dtbo`)** | Same LWH2F CSR base addresses (`audio_return`, `rf_dma`, `rf_capture_dma`, `analog_dma`) and interrupt wiring | `endgame_audio_return.ko` probes CSRs dynamically via signature magic words |
| **Kernel CSR Discovery** | Optional video CSRs (`video_dnr`, `video_cti`, `vbi`, `video_deint`, `video_rf_eq`, `video_phase2`, `video_zoom`, `video_osd`, `video_cc`, `video_health`, `video_snapshot`) self-identify by key/magic nibbles | Cores that omit a feature cleanly omit its sysfs attribute |

## 2. Firmware Directory Layout on DE25-Nano

`/lib/firmware/endgame-linux-trial-v1/` supports both classic single-core installs and multi-core installs:

```text
/lib/firmware/endgame-linux-trial-v1/
├── SHA256SUMS                    # Fail-closed checksum manifest checked by load.sh
├── load.sh                       # Boot-time FPGA Manager loader (runs before DMA binds)
├── playback.dtbo                 # Shared Device Tree Overlay
├── playback.core.rbf             # Single-file RBF OR symlink -> cores/<selected>.core.rbf
└── cores/                        # Optional multi-core directory
    ├── ntsc.core.rbf             # Default NTSC 720p59.94 full-PQ decoder (74.167 MHz)
    ├── direct480.core.rbf        # NTSC Direct 720x480p59.94 / 1440x480i59.94 SD core (27.000 MHz)
    └── pal.core.rbf              # PAL All-in-One: 720p50 (74.25 MHz) + live-switchable 576p50 / 1440x576i50 (27.000 MHz)
```

## 3. Safe Cold-Boot Core Switching (Live DMA Safety)

**Never reconfigure FPGA fabric or unload DMA modules while Linux DMA rings (`endgame_rf_capture`, `endgame_analog_dma`, `endgame_rf_dma`) are pinned.**

Instead, FPGA core switching is strictly cold-boot atomic:

1. Userspace selects an installed, SHA-256-verified FPGA core via the **Web Dashboard (`FPGA core` card -> `POST /api/fpga-core`)** or CLI:
   ```bash
   python3 -m hps.fpga_core --select direct480
   ```
   This verifies the target `.core.rbf` against `/lib/firmware/endgame-linux-trial-v1/SHA256SUMS` and atomically writes the core name to `/var/lib/ld-endgame/fpga-core` (`fsync` + `os.replace`).
2. User clicks **Reboot & load core** in the Web Dashboard (`POST /api/reboot`, which blocks with `409` if an RF capture is active and auto-reconnects when the board comes back online) or runs a clean `systemctl reboot` / power cycle.
3. On next boot, `endgame-fabric-trial.service` executes `load.sh` **before any DMA driver or userspace decoder starts**:
   - Runs `sha256sum -c SHA256SUMS` (fail-closed).
   - Reads `/var/lib/ld-endgame/fpga-core` (defaulting safely to `ntsc` if absent or uninstalled).
   - Atomically updates the `playback.core.rbf` symlink to `cores/<core>.core.rbf`.
   - Records the active core name in `/run/endgame-fpga-core` (exposed by `hps/fpga_core.py` and `/api/status`).
   - Loads `playback.dtbo` via Linux `fpga_manager`.

## 4. `direct480` FPGA Core Capabilities (`audio_video_board_direct480` Revision)

Built from the single `fpga/rtl/` source tree (`DIRECT_480 = 1`, `fpga/ip/pixel_pll_27m.ip` @ exact `27.000000 MHz` = `0.000 ppm` `59.940060 Hz`), `direct480` retains **100% of the RF front-end, closed-loop pilot TBC, 240 MHz 5-field 3D comb, multi-field temporal DOC & donor quarantine, Y/C align, and Phase 2 YIQ DNR / De-Halo / CfL** while supporting VBLANK-atomic live switching (`POST /api/direct480`) between:

- **Scan modes:** `720×480p59.94` (`CEA-861D VIC 2/3`, `1×` PR, 2:3 IVTC + 3-field BWDIF v7, 1:1 vertical) and `1440×480i59.94` (`CEA-861D VIC 6/7`, `2×` PR, 1:1 native interlaced field passthrough with automatic 1-field post-track-jump parity re-lock).
- **Horizontal sampling:** `Rec.601 13.5 MHz` (exact `35:33` 33-phase Q12 Lanczos-2) and `1:1 Raw 4fsc` (centered `720` samples `x = 40..759`, zero horizontal resampling).
- **Aspect signaling:** `4:3` (`VIC 2 / 6`) and `16:9 Squeeze LD` (`VIC 3 / 7`) with live Line 20 WSS Auto-Squeeze, crisp `480p`/`480i` OSD, CEA-608 Closed Captions, and Overscan Edge Mask.

## 5. `pal` FPGA Core Capabilities (`audio_video_board_pal` Revision)

Built from the same `fpga/rtl/` source tree (`PAL_MODE = 1`, `PAL_COMB_MODE = 2`, dual-output `pixel_pll_pal_dual.ip` @ `VCO = 2970 MHz` generating exact `74.250000 MHz` + `27.000000 MHz` through a glitch-free `audio_clk_mux`), `pal` provides full 625/50 PAL LaserDisc decoding (`64 µs` line, `4.43361875 MHz` subcarrier, `928 × 576` active raster, `4 × fsc` WLS TBC, **N±2 3D PAL comb** + 3-tier motion-gated temporal DOC & donor quarantine + 3-line fallback, **2:2 film IVTC** + 3-field BWDIF v7, **PAL analog FM stereo** at `683.6 / 1066.4 kHz` + **EFM digital PCM**) with VBLANK-atomic live runtime output switching (`POST /api/pal-output`) across three HDMI rasters:

- **`720p50` (`1280×720p50`, VIC 19 @ `74.250 MHz`):** Q12 Lanczos-2 scaling across **4:3 Normal** (`960×720`), **16:9 Letterbox Zoom** (`1280×720` with vertical pan), and **16:9 Squeeze LD**.
- **`576p50` (`720×576p50`, VIC 17/18 @ `27.000 MHz`):** Direct 1:1 progressive SD output (`Rec.601 13.5 MHz` Lanczos-2 or `1:1 Raw 4fsc`) via a PAL progressive pair-line source cache (`0` underflows).
- **`576i50` (`1440×576i50`, VIC 21/22 @ `27.000 MHz`, `2×` pixel repetition):** Native 1:1 interlaced field passthrough for CRTs and external scalers (`RetroTINK-4K`, `OSSC`) with automatic parity re-lock.
- **PAL VBI & Subtitles:** Live **Line 23 WSS** (`ETSI EN 300 294`) auto-squeeze + HDMI AVI signaling and hardware **6.9375 Mbit/s WST Teletext (`ETS 300 706`)** slicer decoding **Page 888** (and auto-detected subtitle pages) onto the HDMI overlay across `720p50`, `576p50`, and `576i50`.

## 6. Packaging Multi-Core Releases

`deploy/package_release.py` supports bundling extra FPGA cores alongside the default NTSC image (and emits standalone `ld-endgame-<version>-<core>.core.rbf` upgrade files in `SHA256SUMS.txt`):

```bash
python3 deploy/package_release.py \
  --version v1.5.0 \
  --arm64-dir tmp/arm64-artifacts-v1.5.0 \
  --core-rbf tmp/v150-cores/ntsc.core.rbf \
  --fpga-core direct480=tmp/v150-cores/direct480.core.rbf \
  --fpga-core pal=tmp/v150-cores/pal.core.rbf \
  --out-dir dist/
```

When `--fpga-core` is omitted, `package_release.py` produces the exact classic single-file `firmware/playback.core.rbf` layout with zero behavioral change.
