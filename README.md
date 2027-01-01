# ld-endgame

Standalone real-time **NTSC & PAL LaserDisc RF decoder** targeting the **Terasic DE25-Nano Rev B** (Altera Agilex 5 SoC, `A5EB013BB23BE4SCS`, JTAG ID `0x4362C0DD`) paired with a **Domesday Duplicator ADC board** (v3.0.2, 10-bit parallel @ 40 MSPS).

**ld-endgame** captures raw 40 MSPS RF from any LaserDisc player with an RF-output tap and outputs synchronized **HDMI video** across three modular FPGA cores — **NTSC 720p59.94 HD** (`ntsc`), **NTSC Direct 480p / 480i SD** (`direct480`), and **PAL All-in-One 720p50 / 576p50 / 576i50** (`pal`) — with synchronized **audio** (**NTSC/PAL analog FM stereo**, **EFM digital PCM stereo**, **AC-3 RF 2.0/5.1**, and **DTS-LD 2.0/5.1**), a built-in **HDMI on-screen display** (boot/IP idle screen + live VBI/IVTC/audio status overlay + **CEA-608 Closed Captions** / **PAL WST Teletext Page 888**), a browser **web dashboard** (`hps/audio_web.py`), and optional lossless **Ethernet RF recording / replay** (`.lds`, `.ldf`/`.flac`, and `museld`-compatible ETHADC UDP streaming).

> **LaserDisc primary — NTSC & PAL supported.** All three FPGA cores share the exact frozen HPS SoC shell (`HPS IO Hash 2C6BA7E8...`) and **live-switch in ~4 seconds without rebooting Linux** from the web dashboard — or automatically when inserting an NTSC or PAL disc — without ever reflashing QSPI. Picture quality is the project's highest priority.

---

## Architecture

```text
40 MSPS RF (Domesday Duplicator ADC or Ethernet RF Stream)
  ├─► 17-tap Blind Burst RF Auto-EQ ─► 65-tap Analytic Hilbert BPF ─► Conjugate-Phase FM Demod
  │     ─► RF Audio Sideband Canceller ─► Adaptive 1-fsc RF Dropout Bridge
  │     ─► 30-DSP 5.4 MHz Wideband Post-FM IIR ─► Predicted-Pilot WLS 32-tap Group-Delay TBC
  │     ─► 240 MHz 12-Slot Full 3D Comb (NTSC 5-field dup-twin + Spatial ELA DOC / PAL N±2 3D + 3-tier + Spatial ELA DOC + Y/C-NR)
  │     ─► Sub-Pixel Y/C Auto-Align ─► Wide-I / Narrow-Q (NTSC) or Rec.601 UV (PAL) Chroma LPF
  │     ─► 240 MHz Adaptive FM Luma DNR (3-line detail guard) + 13-tap Rim-Guided De-Halo + CfL Chroma-SR
  │     ─► 10-bit YCbCr 4:4:4 DDR Framebuffer ─► 2:3 / 2:2 Film IVTC Weave + Per-Row Interlaced / 3-Field BWDIF v7
  │     ─► Output Raster Core:
  │          • ntsc:      720p59.94 Q12 Lanczos-2 (4:3 / 16:9 Letterbox + Pan / 16:9 WSS Auto-Squeeze)
  │          • direct480: 27 MHz Native 720×480p59.94 & 1440×480i59.94 (Rec.601 Lanczos-2 or 1:1 Raw 4fsc)
  │          • pal:       Dual-PLL 720p50 (74.25 MHz) + Live-Switchable 720×576p50 & 1440×576i50 (27 MHz)
  │     ─► Overscan Edge Mask + Unified OSD / CEA-608 CC / PAL WST Teletext (Page 888) ─► ADV7513 HDMI (Live AVI)
  │
  ├─► Analog FM Stereo (Dual-Mono/CX14) / EFM Digital PCM / AC-3 RF (2.0/5.1) / DTS-LD (2.0/5.1)
  │     ─► HPS ARM64 Linux (6.12.11, Live Lip-Sync & 5 Hz VU Telemetry) ─► Clock-Matched HDMI I2S (44.1 / 48 kHz muxed MCLK)
  │
  └─► Continuous 40 MSPS RF Capture DMA ─► /dev/endgame-rf-capture
        ─► Lossless TCP/ETHADC Recording, Live RF Diagnostics Workbench & Web Dashboard (port 8080)
```

---

## Key Features

- **RF Front-End & Real-time 3D Comb / TBC (`v1.1.0`):** Blind color-burst 17-tap RF dispersion Auto-EQ (canceling per-disc differential phase), 5.4 MHz wideband post-FM IIR, RF audio sideband canceller, adaptive RF dropout bridge, closed-loop predicted-pilot TBC with WLS 32-tap fractional-delay ROM (`fpga/data/coefficients.bin`, live crosshatch straightness `0.0044 px` RMS), and full 240 MHz 12-slot 3D comb with 2:3 cadence duplicate-field awareness, chroma-guarded VLP, phasor + 1-sided serif rescue, and 5-field Y/C-NR.
- **Motion-Gated Multi-Field Temporal + Edge-Directed Spatial ELA DOC (`v1.5.0` / `v1.6.0`):** Real-time laser-rot dropout concealment across all three FPGA cores (`ntsc`, `direct480`, `pal`) with `0-LSB` bit-exact pass-through on clean pixels and **`0` extra M20Ks / `0` extra DSPs** for the `v1.6.0` spatial engine:
  - **NTSC & Direct480 (`comb3d_donor_flags_cache` + `comb3d_board_line`):** `1`-M20K per-pixel donor dropout flag cache quarantines bad neighbor-field donors; adds motion-gated exact 2:3 film duplicate-twin DOC, co-sited `t±1` backup DOC, **3-direction (`0° / ±45°`) Edge-Directed Spatial ELA** for moving-scene dropouts, and **multi-line rot single-clean-neighbor fallback** — cutting live HDMI dropout spikes on *Night of the Living Dead* by **`-26.4%` mean / `-47.0%` p95** vs. Off (and an additional **`-5.9%` to `-8.1%` mean / `-13.8%` p95** on top of `v1.5.0`).
  - **PAL (`pal_n2_comb_worker`):** 3-tier N±2 temporal DOC with chroma-free, phase-jitter-immune motion detection, sin/cos chroma de-rotation, 3-pixel donor quarantine, **3-direction chroma-free PAL Spatial ELA** (`0° / ±45°` sharp minmod luma + same-V-switch `r-2` chroma recovery with `<1 IRE` error on 75% color bars), and multi-line rot clean-neighbor fallback.
  - **Live `doc_mode` Control & Telemetry (`video_doc` sysfs / `/api/video-doc`):** Frame-atomic live switching between **`Off (Bypass)`**, **`Normal (3D + Spatial ELA, Default)`**, and **`Heavy Rot (Wide 3D + Shallow ELA)`** (mapped into presets: `Pure Raw → Off`, `Default / Animation → Normal`, `Noisy CLV → Heavy Rot`), plus real-time **Temporal vs. Spatial rescued pixel** counters in Signal Health and CSV/JSON Disc Health logs.
- **Chroma & Cleanup Engine (`v1.1.0` / `v1.3.0`):** Vector-edge sub-pixel Y/C delay auto-aligner, asymmetric Wide-I / Narrow-Q chroma demodulation, 13-tap matched-LPF Chroma-from-Luma edge sharpening, **Adaptive FM Luma DNR** (auto-calibrated to each disc's blanking noise floor with a 3-line vertical detail guard), and strictly additive 13-tap rim-guided dark-halo removal.
- **10-bit Broadcast Deinterlacing, 3-Mode Scaling & VBI Automation (`v1.2.0` / `v1.3.0`):** Full 10-bit YCbCr 4:4:4 DDR framebuffer + scaler path, 2:3 film IVTC weave with per-row 60i detection, 3-field BWDIF v7 fallback (live mode + fallback counter on web UI & OSD), Direct720 Q12 Lanczos-2 + anti-ringing scaling with Bayer dither to 720p59.94 across **3 frame-atomic aspect modes** (**4:3 Normal** `960×720`, **16:9 Letterbox Zoom** `1280×720` with `-60..+60` line vertical subtitle pan, and **16:9 Squeeze LD** anamorphic `480→720`), **Line 20 WSS Auto-Squeeze LD** with live **HDMI AVI InfoFrame** aspect signaling (`4:3` ↔ `16:9`, zero video interruption), **Overscan Edge Mask** (`Off / Light / Med / Heavy`), **Line 21 CEA-608 Closed Captions** (`CC1–CC4` bottom-screen HDMI overlay), and **Auto NTSC-J / US Black-Level (`0 IRE`) detection** + **Disc Health Logger** (`JSON` / `CSV` export).
- **Full LaserDisc Audio Suite (`v1.2.0` / `v1.3.0`):** Fast `Auto` track probe (`~0.5 s` carrier-absence reject for AC-3 RF & EFM with VBI Lead-In/CAV Still guard), glitch-free 44.1 kHz / 48 kHz muxed MCLK supporting analog FM stereo (Philips VBI-driven CX14 with 3 s dropout holdover + click-free **Dual-Mono / Commentary** routing: `Stereo`, `Left / Ch 1`, `Right / Ch 2`), EFM digital PCM stereo, AC-3 RF (2.0 LPCM with exact `48k→44.0979k` rate matching or 5.1 IEC 61937 bitstream @ 48 kHz), and DTS-LD (2.0 LPCM or 5.1 bitstream, including legacy 1997–1999 14-bit `FSIZE` compatibility), plus click-free **Lip-Sync Delay (`-40..+150 ms`)** across all 4 decoders and **5 Hz live Audio Health / Stereo Peak & RMS VU / CX14 telemetry**.
- **Zero-Reboot Live FPGA Core Switching & Automatic NTSC / PAL Detection (`v1.6.0`):** Fail-closed hardware-quiesced DMA driver unbind/rebind (`/opt/endgame-boot/switch-core.sh` + ConfigFS `fpga_manager`) switches live between `ntsc`, `direct480`, and `pal` in **`~4.0 s`** with zero reboot and zero web dashboard disconnects (with automatic cold-reboot fallback if a DMA ring is busy/quarantined). A zero-dependency C99 RF standard classifier (`hps/rf_standard_detect.c` → `librf_std_detect.so`) probes 1-block (~3.5 ms) raw 40 MSPS snapshots only when unlocked and automatically loads the matching PAL or preferred NTSC core (`ntsc` vs `direct480`), verified at **100% accuracy** across NTSC/PAL LaserDisc captures with `850 kHz` FM sync-tip / `32+ dB` carrier band separation ([`docs/fpga-cores.md`](docs/fpga-cores.md)).
- **Standalone Appliance UX & Modular 3-Core FPGA Suite (`v1.4.0`):** Cold-boots directly from onboard QSPI flash + microSD (`SW5`: `OFF / ON / ON`) with SHA-256-verified modular FPGA cores ([`docs/fpga-cores.md`](docs/fpga-cores.md)):
  - **`ntsc` (Default):** `1280×720p59.94` (`74.167 MHz`) full-PQ NTSC decoder with 3-mode Lanczos-2 scaling, 2:3 IVTC + BWDIF v7, Line 20 WSS, and Line 21 CEA-608 CC.
  - **`direct480`:** `27.000 MHz` (`0.000 ppm` `59.94 Hz`) native **`720×480p59.94`** (VIC 2/3) & **`1440×480i59.94`** (VIC 6/7, `2×` PR) SD passthrough for CRTs and external scalers (`RetroTINK-4K`, `OSSC`), with live Rec.601 Lanczos-2 / `1:1 Raw 4fsc` switching.
  - **`pal` (All-in-One 625/50):** Dual-output IOPLL (`74.250 MHz` + `27.000 MHz`, glitch-free clock mux) delivering **N±2 3D PAL comb** + 3-line fallback, **2:2 film IVTC** + BWDIF v7, **PAL analog FM stereo** (`683.6 / 1066.4 kHz`) + EFM digital PCM, **Line 23 WSS** Auto-Squeeze, **hardware 6.94 Mbit/s WST Teletext (`ETS 300 706`, Page 888)** subtitles, and VBLANK-atomic live switching across **`1280×720p50`** (VIC 19), **`720×576p50`** (VIC 17/18), and **`1440×576i50`** (VIC 21/22, `2×` PR).
  - Unified HDMI text OSD (`fpga/rtl/video_text_osd.sv`) adapts cleanly across 720p, 480p/480i, and 576p/576i, displaying top-right **`ld-endgame`** + amber **`Booting...`** → live cyan **`<ip>:8080`**, plus web-toggleable status overlay (showing active **`DOC:NRM` / `DOC:HVY` / `DOC:OFF`** mode, VBI, IVTC, and audio lock), a 5-second **`AUTO-SWITCH -> ...`** confirmation banner on automatic NTSC/PAL core switches, and subtitle/CC rows.
- **Live RF Diagnostics Workbench (`v1.6.0`, `0` FPGA ALMs):** On-demand collapsible browser oscilloscope suite (`hps/rf_diagnostics.py` + C99 `librf_std_detect.so`, **`~55 ms`** per snapshot on Cortex-A55, **zero CPU & zero RF DMA overhead** when collapsed or paused) featuring a **Domesday 10-bit ADC Headroom & Clipping meter** (`0–1023`, `% FS`, `% clip`, sweet-spot guide), plain-English **Signal Advisor** hints, **Hold Ref / Clear Ref** dashed ghost trace overlays for live player-tuning A/B comparisons, one-click **Save Scope PNG** export, a 256-bin **RF Spectrum (`0–18 MHz`)** with annotated EFM / Audio / AC-3 / FM bands and live CNR/MTF pills, a 320-bin **Horizontal Line Waveform Monitor (IRE)** with min/mean/max envelope, and a **Chroma Vectorscope** with 75% SMPTE/EBU color-bar targets (`<1°` burst-locked phase accuracy). Strictly returns `HTTP 409` during RF capture, ETHADC, Ethernet replay, or live core switches.
- **Browser Control Dashboard (`hps/audio_web.py`, single-lock `video_snapshot`):** One-tap picture presets (**Default**, **Noisy CLV**, **Animation**, **Pure Raw**, preserving NTSC black-level setup), **Dropout concealment (`Off / Normal / Heavy Rot`)**, **Display Aspect / Zoom** + **Vertical Subtitle Pan** + **Auto-Squeeze LD (WSS)** + **Overscan Edge Mask**, **Closed Captions (`CC1–CC4`)** / **PAL Teletext (`Page 888`)**, live **Signal health** panel with **DOC rescued** (Temporal vs. Spatial) card, 60-second rolling SVG sparkline and **Disc Health Report (`JSON` / `CSV`)** export, live **Audio health & levels** panel (stereo Peak/RMS VU bars, CBS CX14 gain reduction, codec lock & error counters), collapsible **RF Diagnostics Workbench**, **Auto NTSC-J / US 0 IRE** black-level detection, audio source preference, **Analog Channel** router, **Lip-Sync Delay** slider, resampler quality, AC-3/DTS output mode, CX expander, RF Auto-EQ, 5.4 MHz wideband FM, advanced PQ toggles, Y/C DNR, de-halo, CTI, RF MTF, live Philips VBI readout, IVTC/BWDIF fallback counter + reset, HDMI OSD toggle, and ETHADC UDP streaming.

### Mobile Web Dashboard (`http://<device-ip>:8080`)

<p align="center">
  <img src="docs/images/web-dashboard-mobile.png" alt="ld-endgame v1.6.0 mobile web dashboard showing Playback Status with VBI and IVTC readout, live Signal Health with Temporal vs Spatial DOC Rescued telemetry and 60s sparkline, HPS CPU usage, HDMI OSD and CEA-608 Closed Captions, Picture Cleanup with Presets and Dropout Concealment (3D + Spatial ELA), zero-reboot FPGA Core Switcher with Auto-detect NTSC/PAL, HDMI Output with Aspect/Zoom and WSS Auto-Squeeze, Audio Settings with Dual-Mono and Lip-Sync, and ETHADC streaming" width="840">
</p>

### Live RF Diagnostics Workbench (`v1.6.0`)
*On-demand browser RF test bench (`~55 ms` per snapshot on ARM64 Cortex-A55, zero overhead when closed): 10-bit Domesday ADC Headroom & Clipping meter, plain-English Signal Advisor, Hold Ref comparison trace, Save Scope PNG, 0–18 MHz RF Spectrum, IRE Line Waveform Monitor, and Burst-Locked Chroma Vectorscope (shown on live PAL 75% EBU Color Bars RF).*

<p align="center">
  <img src="docs/images/rf-diagnostics-workbench.png" alt="ld-endgame v1.6.0 RF Diagnostics Workbench showing Domesday 10-bit ADC Headroom meter at 76% FS with Signal Advisor, 0-18 MHz RF Spectrum, PAL EBU 75% Color Bars Horizontal Line Waveform Monitor in IRE, and Burst-Locked Chroma Vectorscope hitting all six EBU target boxes" width="900">
</p>

---

## Picture Quality Comparisons

All **`ld-endgame`** frames and videos below are live 720p59.94 HDMI captures from the DE25-Nano FPGA (captured via a **Hama USB3 HDMI capture stick**, calibrated against SMPTE color bars), frame-matched and pixel-aligned against **`ld-decode`** (`ntsc3d` + dropout correction, NR off), **`museld`** (`--nr off` and `--nr low`), and (where captured simultaneously from the same player) the **LaserDisc player's composite output** (captured via an **Osprey-260e**). Both **raw (`DNR Off`)** and **DNR-enabled** outputs are shown side by side for apples-to-apples comparison.

### LightYears Reference Patterns (SMPTE Color Bars, Multiburst & Crosshatch — All NR Off)
*Pure raw decoder comparison (`DNR Off` on all three decoders): live `ld-endgame` delivers clean SMPTE bar transitions with zero dot crawl, resolves the 4.2 MHz multiburst packet cleanly with minimal cross-color rainbowing, and holds `0.0044 px` RMS vertical line straightness on the crosshatch pattern (archival `.ldf` RF capture; no composite output).*

<p align="center">
  <img src="docs/images/cmp-lightyears.png" alt="3-way raw LightYears SMPTE Color Bars, Multiburst, and Crosshatch comparison (all NR off): ld-endgame vs ld-decode ntsc3d vs museld" width="900">
</p>

### The Endless Summer II (Sunset Text & 3D Comb Serif Rescue — Raw & DNR)
*Top row: raw decoder output (`NR Off` across all three RF decoders). Bottom row: `ld-endgame` shipping defaults (`Y=Low, C=Med, De-Halo=High, CTI=Med`), `museld --nr low`, and the LaserDisc player's composite output.*

<p align="center">
  <img src="docs/images/cmp-endless-summer.png" alt="6-panel raw and DNR comparison on The Endless Summer II: ld-endgame, ld-decode ntsc3d, museld, and LD Player Composite" width="900">
</p>

### Terminator 2 — Sarah's Arm (De-Halo High, Detail & Shadow Noise — Raw & DNR)
*Top row: pure raw decoder output (`DNR & De-Halo Off` on `ld-endgame`, `NR Off` on `ld-decode` and `museld`). Bottom row: `ld-endgame` shipping defaults (`Y=Low, C=Med, De-Halo=High, CTI=Med`) vs `museld --nr low` vs the LaserDisc player's composite output.*

<p align="center">
  <img src="docs/images/cmp-t2-sarah.png" alt="6-panel raw and DNR comparison on Terminator 2 Sarah's arm: ld-endgame with De-Halo High, ld-decode ntsc3d, museld, and LD Player Composite" width="900">
</p>

### PAL 625/50 Reference & Live-Action Comparison (`v1.4.0` — PM5544, GGV Multiburst & Marbella Vice)
*Live DE25-Nano `pal` FPGA core (**N±2 3D PAL comb** + 3-line motion fallback, 720p50 HDMI) compared side by side against **`ld-decode`** (`transform3d + DOC`) and **`museld`** (`pal-rf, NR Off`): razor-straight PM5544 grid geometry, rainbow-free 5.0 MHz multiburst separation, and clean motion-adaptive decoding on real PAL LaserDisc video.*

<p align="center">
  <img src="docs/images/cmp-pal.png" alt="3-way PAL 625/50 comparison across Philips PM5544 test card, GGV Multiburst, and Marbella Vice: ld-endgame v1.4.0 PAL N+-2 3D Comb vs ld-decode transform3d vs museld pal-rf" width="900">
</p>

### Moving-Scene Spatial ELA DOC (`v1.6.0` — *Night of the Living Dead*)
*Live DE25-Nano `ntsc` 720p59.94 HDMI captures from the exact same heavily laser-rotted *Night of the Living Dead* CLV disc (`00:31:07`): comparing **`DOC Off`** vs. **`v1.5.0 Temporal DOC`** vs. **`v1.6.0 3D + Spatial ELA DOC`** (`0` extra M20Ks / `0` extra DSPs). Top row: moving diagonal collar where `v1.5.0` temporal DOC intentionally passes motion through (`455` spike px) while `v1.6.0` 3-direction (`0° / ±45°`) Spatial ELA heals the moving dropouts cleanly without stair-stepping (`217` spike px). Bottom row: multi-line rainbow rot gash healed by the `v1.6.0` single-clean-neighbor fallback (`742 → 363` spike px).*

<p align="center">
  <img src="docs/images/cmp-doc-v160.png" alt="3-way live HDMI dropout concealment comparison on Night of the Living Dead: DOC Off vs v1.5.0 Temporal DOC vs v1.6.0 3D plus Spatial ELA DOC with 2.6x detail crops on moving collar and multi-line rot" width="900">
</p>

### Synchronized Video Comparisons (`59.94p`)

Frame-synced and spatially aligned clips comparing live **`ld-endgame` v1.1.0** (DE25-Nano FPGA via **Hama USB3 HDMI stick**, shipping defaults `Y=Low, C=Med, De-Halo=High, CTI=Med`, Phase 1 `RF Auto-EQ` + `5.4 MHz FM` + Phase 2 enabled), **`ld-decode`** (`ntsc3d` + dropout correction, deinterlaced via `bwdif` for 60i / `fieldmatch + bwdif` for 24p film), **`museld`** (`NTSC RF · NR Low`), and — where captured simultaneously — the **LaserDisc player's composite output** (**Osprey-260e**, shown in a 2×2 4-way grid), all from the same 40 MSPS RF captures with synced stereo audio.

#### Light Years Ahead — Crimson & Gold Silk Kimono (`60i` · 3-Way)
*Intricate gold embroidery, diagonal woven texture, and deep crimson saturation — 3D comb separation and 60i motion (archival `.ldf` RF capture; no composite).*

https://github.com/user-attachments/assets/69457ecd-c076-4909-ac25-57c0f64ee170

#### The Endless Summer II — Sunset Opening & Title (`24p IVTC` · 2×2 4-Way w/ Composite)
*Blazing red sunset and serif title cards over breaking waves — 2:3 film weave, clean gradients, and zero title checkerboard (`ld-endgame` | `ld-decode` / `museld` | `LD Player Composite`).*

https://github.com/user-attachments/assets/7de1df92-6181-4478-b673-2a33310d31d9

#### The Endless Summer II — Pipeline Surfing & Barrel Ride (`24p IVTC` · 2×2 4-Way w/ Composite)
*Sunlit stand-up surfing down towering Pipeline wave faces and deep foaming barrel carving (`ld-endgame` | `ld-decode` / `museld` | `LD Player Composite`).*

https://github.com/user-attachments/assets/994cc4ac-8f2a-4ba2-911a-84f776f5491b

#### Terminator 2 — Dyson Study & Laser Sight (`24p IVTC` · 3-Way)
*Signature blue night lighting, CRT monitor glow, red laser sight, and high-contrast edges with De-Halo High (RF-only capture; no composite).*

https://github.com/user-attachments/assets/86f39d87-70ea-44ce-b122-7c756ee33b0d

---

## Verified FPGA Fit & Signoff (`v1.6.0`, 2027-01-01)

Canonical project: [`fpga/audio_video_board.qpf`](fpga/audio_video_board.qpf) (Quartus Prime Pro **26.1.1**, 100% relative paths, zero redistributed Intel/Altera generated RTL — see [`fpga/README.md`](fpga/README.md) and [`docs/fpga-cores.md`](docs/fpga-cores.md)). All three cores pass **`0.000 ns` TNS** across every clock domain, **`0 / 34` High DRC**, **`0 / 7` Expanded CDC (`signoff.tcl`)**, **`+0` M20Ks / `+0` DSPs** vs. `v1.5.0`, and preserve the exact frozen **HPS IO Hash `2C6BA7E8...`**:

| Metric (`A5EB013BB23BE4SCS`) | `ntsc` (`720p59.94`, `SEED 29`) | `direct480` (`480p/480i`, `SEED 29`) | `pal` (`720p/576p/576i`, `SEED 33`) | Device Limit |
|---|---|---|---|---|
| ALMs | 44,317 (95%) | 43,469 (93%) | 42,980 (92%) | 46,800 |
| LABs | 4,680 (100%) | 4,669 (100%) | 4,670 (100%) | 4,680 |
| M20K RAM blocks | 326 (91%) | 317 (89%) | 309 (86%) | 358 |
| Physical DSP Blocks Needed | 153 (81%) | 147 (78%) | 148 (79%) | 188 |
| IOPLLs | 7 | 7 | 7 | 11 |
| Worst setup slack (all clocks) | `+0.030 ns` (`240 MHz`) | `+0.144 ns` (`240 MHz`) | `+0.099 ns` (`hdmi_capture`; `+0.280 ns` @ `240 MHz`) | `≥ 0.000 ns` (`0.000 ns` TNS) |
| Hold / Recovery / Removal / MPW | `0.000 / +3.871 / +0.048 / +0.220 ns` | `0.000 / +3.659 / +0.132 / +0.220 ns` | `0.000 / +3.863 / +0.032 / +0.220 ns` | `≥ 0.000 ns` (`0.000 ns` TNS) |
| DRC / Expanded CDC (`signoff.tcl`) | `0/34` High · `0/7` CDC | `0/34` High · `0/7` CDC | `0/34` High · `0/7` CDC | `0` violations |
| HPS IO Hash & Cold Boot | `2C6BA7E8...` · `fpga0=operating` | `2C6BA7E8...` · `fpga0=operating` | `2C6BA7E8...` · `fpga0=operating` | Frozen match |

---

## Hardware Setup, Prebuilt Releases & Flashing

- **Fastest path (no Quartus / kernel build needed):** See [`deploy/README.md`](deploy/README.md) for the turnkey SD installer (`sudo ./install.sh`) and prebuilt GitHub Release assets (`de25-qspi.jic`, `de25-sd-bundle.tar.gz`, `playback.core.rbf`).
- **Build from source & hardware wiring:** See [`docs/HARDWARE_SETUP.md`](docs/HARDWARE_SETUP.md) for the complete BOM, verified Domesday Duplicator v3.0.2 `J102` ↔ DE25-Nano `JP1` (`GPIO_0`) pinout, Quartus build + HPS-first QSPI/RBF packaging, and `SW5` switch settings. See [`docs/STANDALONE_BOOT.md`](docs/STANDALONE_BOOT.md) for the Linux boot chain and SD layout.

---

## Host CLI Tools (`host/`)

All host CLI tools work as either `python host/<tool>.py` or `python -m host.<tool>`. Packed `.lds` streaming and recording require only the Python standard library (`ssh` on `PATH`); lossless `.ldf`/`.flac` streaming additionally uses `numpy` ([`requirements.txt`](requirements.txt)) and `ffmpeg`/`ffprobe`.

### Stream a recorded RF capture (`.lds` or `.ldf`/`.flac`) to the DE25-Nano
One-command turnkey replay (automatically preempts live ADC via `stream_lease`, allocates a session, streams the entire file or requested window, and returns to live ADC when done):
```sh
# Play an entire .ldf / .flac / .lds capture:
python -m host.rf_stream_send capture.ldf --board root@ldendgame.local

# Play a specific excerpt (or pass --ssh-config /path/to/de25.conf if needed):
python -m host.rf_stream_send capture.ldf --board root@ldendgame.local --start 00:01:00 --duration 00:05:00

# Direct TCP mode (when the board RFS1 receiver is already listening on port 5821):
python -m host.rf_stream_send capture.ldf --host <de25-ip> --start 00:01:00 --duration 00:05:00
```

### Record lossless 40 MSPS `.lds` RF over Ethernet from the live DE25-Nano ADC
Publishes the `.lds` file atomically only after a verified zero-loss `END` frame (stop cleanly with `Ctrl-C`, `--duration`, or `--stop-file`):
```sh
# Record until Ctrl-C:
python -m host.record_rf output.lds --board root@ldendgame.local

# Record an exact timed duration (e.g. 5 minutes):
python -m host.record_rf output.lds --board root@ldendgame.local --duration 00:05:00
```

### Receive a bounded TCP `.lds` / `.s16` stream locally
```sh
python -m host.tcp_recording --bind 127.0.0.1 --port 9900 --output-dir ./captures --format lds
```

---

## Quick Start & Regression Tests

### 1. Production RTL Simulation + HPS/Host Python Tests (Windows + Questa FSE)
Runs all **67 self-checking Questa testbenches** against `fpga/rtl/` (NTSC, Direct 480p/480i, PAL 720p50/576p50/576i50, N±2 3D comb, multi-field temporal + 3-direction Spatial ELA DOC & donor quarantine, 2:3 & 2:2 IVTC, BWDIF, Teletext/WSS/CC) — omit `-ProductionOnly` to also run all **210 Windows Python unit tests**:
```powershell
./scripts/run_sim.ps1 -ProductionOnly
```

### 2. HPS & Host Python Unit Tests Only (stdlib-only, fast)
```powershell
./scripts/check_hps_software.ps1
```

### 3. HDMI PQ Metric Unit Tests (`numpy`, `Pillow`)
```sh
python -m unittest scripts.test_hdmi_pq_metrics -v
```

### 4. Linux Drivers, C/C++ UBSan, Native Libs & ARM64 Kernel Modules (Linux / WSL)
Runs 6 C driver/ring UBSan suites, 2 UAPI header checks, 7 C++20 audio/DMA UBSan suites (+ AC-3 RF & DTS-LD UBSan suites), native `ethadc_packets.so` / `rf_live_pack.so` / `librf_std_detect.so` builds + 121 POSIX Python tests, and (when `KDIR` is set) `W=1 -Werror` out-of-tree ARM64 `.ko` builds:
```sh
bash scripts/check_linux_driver.sh
# With the pinned Terasic DE25 ARM64 kernel tree (hps/linux/de25-bsp.json):
KDIR=/path/to/linux-6.12.11 ARCH=arm64 CROSS_COMPILE=aarch64-none-linux-gnu- \
  bash scripts/check_linux_driver.sh
```

---

## Repository Layout

| Path | Role |
|---|---|
| [`fpga/`](fpga/README.md) | Canonical Quartus Prime Pro 26.1.1 FPGA project (`audio_video_board.qpf`, `rtl/`, `data/`, `constraints/`, `ip/`, `custom_ip/`, `qsys/`, `signoff.tcl`) |
| `hps/` | DE25 ARM64 runtime: Linux kernel drivers (`hps/linux/`), web dashboard (`audio_web.py`), VBI/OSD renderers, RF/ADC/replay owners, ETHADC sender, C/C++ audio decoders, and unit tests |
| `host/` | PC RF streaming sender (`rf_stream_send.py`), Ethernet RF recorder (`record_rf.py`), TCP receiver (`tcp_recording.py`), and C++/Python tests |
| `sim/` | Self-checking SystemVerilog testbenches for `fpga/rtl/` |
| `decoder/` | Offline Python/NumPy NTSC/PAL FM, TBC, 3D comb, and RGB reference models & fixtures |
| [`scripts/`](scripts/README.md) | Regression runners (`run_sim.ps1`, `check_hps_software.ps1`, `check_linux_driver.sh`, `test_hdmi_pq_metrics.py`) and ROM/font generators |
| [`deploy/`](deploy/README.md) | Turnkey DE25-Nano SD installer (`install.sh`), systemd units, U-Boot/DT sources, and audited GitHub Release packager (`package_release.py`) |
| [`docs/`](docs/HARDWARE_SETUP.md) | Hardware wiring/BOM/flashing guide (`HARDWARE_SETUP.md`), standalone boot guide (`STANDALONE_BOOT.md`), and technical docs |
| [`LICENSE`](LICENSE) / [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) | Licensing and upstream open-source attributions |

---

## License & Attribution

Original code in **ld-endgame** is licensed under the **GNU General Public License v3.0 or later (`GPL-3.0-or-later`)** — see [`LICENSE`](LICENSE). Linux kernel drivers under `hps/linux/` are licensed under **`GPL-2.0-only`** (`MODULE_LICENSE("GPL")`), and `fpga/rtl/bwdif_component.sv` is licensed under **`LGPL-2.1-or-later`** (following FFmpeg BWDIF/YADIF). See [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) for full license boundaries and upstream attributions (`ld-decode`, FFmpeg, `liba52`, `libdca`, Domesday Duplicator, `museld`, Terasic DE25-Nano).
