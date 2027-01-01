# Canonical DE25-Nano FPGA Project (`fpga/`)

Single version-controlled Quartus Prime Pro **26.1.1** project (`audio_video_board.qpf`) targeting the **Terasic DE25-Nano Rev B** (`A5EB013BB23BE4SCS`, Agilex 5 SoC) for **ld-endgame**.

## Architecture Highlights
- **RF Front-End & TBC:** 65-tap analytic Hilbert bandpass (`ntsc_rf_analytic65`), conjugate-phase FM demodulator (`ntsc_fm_conj_phase`), causal 1-fsc RF dropout bridge (`fm_repair_1fsc_bridge`), 30-DSP hard-chainout post-FM IIR (`ntsc_fm_iir_block_pass`), 2-bit RF confidence, hardened VSYNC/EQ holdover, 6-DSP M20K-ring `folded_sync`, closed-loop predicted-pilot TBC with WLS 32-tap fractional-delay ROM (`data/coefficients.bin`), and inner-20-px `burst32_phase` AGC.
- **Full 3D Comb, Temporal DOC & Picture Quality:** 240 MHz 12-slot 1-lane NTSC 3D comb (`comb3d_board_line` + `comb3d_donor_flags_cache`: full raw Q9 `t±2`, donor quarantine + 2:3 dup-twin & `t±1` multi-field temporal DOC, chroma-guarded VLP, phasor + 1-sided serif rescue, 5-field Y/C-NR), PAL N±2 3D comb (`pal_n2_comb_worker`: 3-tier motion-gated temporal DOC with chroma-free motion detection, sin/cos de-rotation, and 3-pixel donor quarantine), 80 MHz 4-DSP equiband `rgb_phase_filter_240`, Broadcast AGC + 240 MHz 1-lane YIQ DNR / de-halo / CTI / Bayer dither (`ntsc_yiq_dnr_preview`).
- **Deinterlacing, Multi-Raster Scaling & OSD:** 2:3 & 2:2 IVTC weave + per-row interlaced detection + 3-field BWDIF v7 fallback (with live mode & fallback counter CSR `0x5642`), Direct720 Q12 Lanczos-2 + anti-ringing scaling (`ntsc` **720p59.94**, `direct480` **480p/480i**, `pal` live-switchable **720p50/576p50/576i50**), Philips VBI + Line 20/23 WSS + Line 21 CEA-608 CC + hardware 6.94 Mbit/s PAL WST Teletext slicer, and unified HDMI text OSD + idle screen (`video_text_osd`).
- **Audio & HPS Subsystems:** Analog FM stereo, EFM digital PCM stereo, AC-3 RF 2.0/5.1, and DTS-LD 2.0/5.1 via HPS ARM64 Linux (`44.1 kHz` / `48 kHz` glitch-free muxed MCLK), simultaneous continuous 40 MSPS RF capture DMA (`rf_capture`), and clean SystemVerilog AXI4 bridges (`qsys_top.sv`, `axi4_replay_payload_bridge.sv`, `axi4_lwhps_csr_bridge.sv`, `axi4_f2sdram_write_arb.sv`).

## Directory Layout
- `audio_video_board.qpf`, `audio_video_board.qsf`, `audio_video_board_direct480.qsf`, `audio_video_board_pal.qsf` — self-contained 3-core project (`ntsc`, `direct480`, `pal`) using 100% relative paths.
- `rtl/` — project-authored SystemVerilog/Verilog modules (zero redistributed Intel/Altera generated RTL; built-in Quartus `ipm_cdc_*` macros and Agilex 5 `tennm_mac` primitives are resolved directly by Quartus).
- `data/` — filter, trig, font, and WLS TBC ROM initialization files (resolved via `SEARCH_PATH data`).
- `constraints/` — active `.sdc` timing and CDC constraints.
- `ip/` — Quartus `.ip` and `.qsys` XML definitions (generated vendor IP output is gitignored and recreated locally by `quartus_ipgenerate`).
- `custom_ip/` — Platform Designer `_hw.tcl` metadata (`f2sdram_adapter`, `audio_return_csr`).
- `qsys/` — project-authored HPS DMA / audio bridge RTL libraries (`analog_writer`, `packed_replay`, `rf_capture`, `rf_reset_join`).
- `signoff.tcl` — post-fit ADC I/O, block timing, and expanded CDC DRC signoff script.

## Build & Verification Commands
Run from `fpga/` with Quartus Prime Pro **26.1.1** (`quartus/bin64`) on `PATH`:

```powershell
# 1. Generate vendor IP and verify clean elaboration
quartus_ipgenerate audio_video_board
quartus_syn --analysis_and_elaboration audio_video_board

# 2. Full compile (synthesis, fit, timing, assembly) — swap revision for direct480 / pal
quartus_sh --flow compile audio_video_board -c audio_video_board
quartus_sh --flow compile audio_video_board -c audio_video_board_direct480
quartus_sh --flow compile audio_video_board -c audio_video_board_pal

# 3. Post-fit ADC / block timing / expanded CDC signoff (pass revision for direct480 / pal)
quartus_sta -t signoff.tcl audio_video_board audio_video_board
quartus_sta -t signoff.tcl audio_video_board audio_video_board_direct480
quartus_sta -t signoff.tcl audio_video_board audio_video_board_pal
```

For HPS-first QSPI / Linux FPGA Manager packaging (`playback.core.rbf` + `ld-endgame.hps.jic`), see [`docs/HARDWARE_SETUP.md`](../docs/HARDWARE_SETUP.md#3-building-the-fpga-bitstreams-quartus-prime-pro-2611).
