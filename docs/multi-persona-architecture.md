# Multi-Persona Bitstream Architecture & Frozen SoC Shell Contract

> **Why multi-persona instead of stuffing every TV standard into one image?**
> The Agilex 5 `A5EB013BB23BE4SCS` fabric is at **93% ALMs / 90% M20K** for the full NTSC 3D comb + Phase 2 PQ + 2:3 IVTC + Direct720 pipeline. Keeping each video standard / output mode as its own clean, timing-closed `.core.rbf` bitstream gives every persona the full 46,800 ALMs, 358 M20Ks, and 188 DSPs without sacrificing NTSC picture quality.

## 1. Frozen SoC Shell Contract

Because `ld-endgame` boots HPS-first from QSPI flash (`*.hps.rbf` / `.jic`) and loads the FPGA core fabric from Linux via `fpga_manager` (`playback.dtbo` + `playback.core.rbf`), **every persona `.core.rbf` MUST preserve the exact SoC Shell contract** so QSPI flash and the HPS Linux SD image never need to change:

| Contract Surface | Frozen Requirement | Verification Gate |
|---|---|---|
| **Device & HPS IO Hash** | `A5EB013BB23BE4SCS`, HPS IO Hash `2C6BA7E8C20329D626BCDDC6204E6720BA22DE4069CB722CB794C0B9EFA5E3EC` | Checked in `quartus_pfg` / signoff report |
| **SoC Shell RTL** | `fpga/rtl/qsys_top.sv` (`hps`, `emif_io96b_lpddr4_0`, `axil_driver_calibration`, `f2h_axi_bridge`, `f2sdram_axi_bridge`, `lwh2f_axi_bridge`) | Unchanged pinout, DQ swizzle, clocks |
| **Clocks** | `155 MHz` LPDDR4 EMIF, `80/240/100 MHz` `core_pll`, `11.289/12.288 MHz` audio PLLs, `pixel_pll` (persona-specific pixel clock allowed, e.g. `74.167 MHz` 720p59.94, `74.25 MHz` 720p50, or `27.0 MHz` 480i/576i) | `0.000 ns` TNS across all domains |
| **Device Tree Overlay (`playback.dtbo`)** | Same LWH2F CSR base addresses (`audio_return`, `rf_dma`, `rf_capture_dma`, `analog_dma`) and interrupt wiring | `endgame_audio_return.ko` probes CSRs dynamically via signature magic words |
| **Kernel CSR Discovery** | Optional video CSRs (`video_dnr`, `video_cti`, `vbi`, `video_deint`, `video_rf_eq`, `video_phase2`, `video_zoom`, `video_osd`, `video_cc`, `video_health`, `video_snapshot`) self-identify by key/magic nibbles | Personas that omit a feature cleanly omit its sysfs attribute |

## 2. Firmware Directory Layout on DE25-Nano

`/lib/firmware/endgame-linux-trial-v1/` supports both the classic single-file NTSC install and multi-persona installs:

```text
/lib/firmware/endgame-linux-trial-v1/
├── SHA256SUMS                    # Fail-closed checksum manifest checked by load.sh
├── load.sh                       # Boot-time FPGA Manager loader (runs before DMA binds)
├── playback.dtbo                 # Shared Device Tree Overlay
├── playback.core.rbf             # Single-file RBF OR symlink -> personas/<selected>.core.rbf
└── personas/                     # Optional multi-persona directory
    ├── ntsc.core.rbf             # Default NTSC 720p59.94 full-PQ decoder
    ├── pal.core.rbf              # (Future) PAL 720p50 decoder
    └── 480i.core.rbf             # (Future) Unscaled 480i/576i passthrough
```

## 3. Safe Cold-Boot Persona Switching (Live DMA Safety)

**Never reconfigure FPGA fabric or unload DMA modules while Linux DMA rings (`endgame_rf_capture`, `endgame_analog_dma`, `endgame_rf_dma`) are pinned.**

Instead, persona switching is strictly cold-boot atomic:

1. Userspace selects an installed, SHA-256-verified persona via `hps.persona`:
   ```bash
   python3 -m hps.persona --select ntsc
   ```
   This verifies the target `.core.rbf` against `/lib/firmware/endgame-linux-trial-v1/SHA256SUMS` and atomically writes the persona name to `/var/lib/ld-endgame/persona` (`fsync` + `os.replace`).
2. User performs a clean `systemctl reboot` (or power cycle).
3. On next boot, `endgame-fabric-trial.service` executes `load.sh` **before any DMA driver or userspace decoder starts**:
   - Runs `sha256sum -c SHA256SUMS` (fail-closed).
   - Reads `/var/lib/ld-endgame/persona` (defaulting safely to `ntsc` if absent or uninstalled).
   - Atomically updates the `playback.core.rbf` symlink to `personas/<persona>.core.rbf`.
   - Records the active persona name in `/run/endgame-persona` (exposed by `hps/persona.py` and `/api/status`).
   - Loads `playback.dtbo` via Linux `fpga_manager`.

## 4. Packaging Multi-Persona Releases

`deploy/package_release.py` supports bundling extra personas alongside the default NTSC image:

```bash
python3 deploy/package_release.py \
  --version v1.2.0 \
  --arm64-dir tmp/arm64 \
  --core-rbf tmp/ntsc/playback.core.rbf \
  --persona pal=tmp/pal/playback.core.rbf \
  --out-dir dist/
```

When `--persona` is omitted, `package_release.py` produces the exact classic single-file `firmware/playback.core.rbf` layout with zero behavioral change.
