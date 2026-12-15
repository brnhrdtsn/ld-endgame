# ld-endgame — Agent Context & Standing Rules

## Top Priorities & Standing Rules
- **Picture quality is the project's highest priority.** Keep the full 3D comb in the video pipeline. Resource optimizations must preserve or improve picture quality.
- **NTSC first:** PAL development is deferred (preserve existing PAL reference code/tests, but do not let PAL gate NTSC).
- **LaserDisc primary:** Keep player-specific assumptions out of the core architecture. VHS is a possible future extension, not immediate scope.
- **Deterministic signal processing:** Conventional FPGA/HPS decoding is the primary path (full 3D comb, 2:3 IVTC weave + 3-field BWDIF v7 fallback, Direct720 Q12 Lanczos-2 + AR scaling at 720p59.94).

## Target Hardware & Clocks
- **Target FPGA (`VERIFIED`):** Terasic **DE25-Nano Rev B (B0)**, Agilex 5 **`A5EB013BB23BE4SCS`** (JTAG ID `0x4362C0DD`). Never use legacy `...E4S` images.
- **Toolchain:** Quartus Prime **Pro 26.1.1**.
- **Device resource limits:** **46,800 ALMs**, **4,680 LABs**, **358 M20K RAM blocks**, **188 physical DSP sites**, **11 IOPLLs**. Always report DSP usage from the detailed fitter `DSP Blocks Needed` table out of **188** (never the headline `376` denominator).
- **ADC:** Domesday Duplicator ADC board (v3.0.2), 10-bit parallel @ 40 MSPS (`ADC_CLK` = 80 MHz / 2).
- **HPS Linux:** Ubuntu 22.04.3, kernel `6.12.11` (aarch64). `/run` is executable tmpfs; `/tmp` is SD ext3.
- **Clocks (7/11 IOPLLs, 5/5 HVIO):** `155 MHz` LPDDR4B EMIF (`mem_clk`/`axil_clk`), `80 MHz` core + `240 MHz` time-folded DSP + `100 MHz` HPS interconnect (`core_pll`, `VCO=2400 MHz`), `74.159667 MHz` 720p59.94 pixel clock (`pixel_pll`), `11.2890625 MHz` 44.1 kHz (`audio_pll`) & `12.288136 MHz` (`+11.0 ppm`) 48 kHz (`audio_pll_48k`) glitch-free muxed audio MCLK (`audio_clk_mux`), plus `50 MHz` board clocks (`CLOCK1_50`/`CLOCK2_50`).

## Hardware Safety & FPGA Signoff Rules
- **Never silently change** physical package pins, I/O voltage standards, clock-capable inputs, differential pairs, LPDDR4 EMIF/DQ swizzle, or board power behavior. Ask before substantial architectural or external-memory/IO-bank/power changes.
- **Cold reset vs. runtime restart:** Live AXI interfaces (`EMIF`, `F2SDRAM`, `F2H`) must never be asynchronously flushed on runtime restart or PLL loss.
- **Synthesis guardrails:** Under `OPTIMIZATION_MODE AGGRESSIVE_AREA`, keep entity-scoped `DONT_MERGE_REGISTER ON` on `ipm_cdc_async_rst`, `ipm_cdc_1clk_sync`, `rf_hps_quiesce`, `rf_capture_reset_join`, `ddd_adc_capture`, and `fast_slots` so Quartus does not merge independent CDC/reset synchronizers or fold 240 MHz phase markers into the 40 MHz ADC clock divider.
- **Fail-closed timing/CDC signoff:** Preserve `get_collection_size` assertions in SDCs. Never waive project-RTL High CDC/reset/timing findings (only reviewed Intel JTAG `altsource_probe`/`alt_sld_fab_0` debug IP findings are accepted).
- **Live DMA safety:** Never unload kernel DMA modules or JTAG-reconfigure the FPGA while HPS DMA rings are live/pinned; cleanly power down Linux first.

## Coding & Verification Rules
- Prefer **SystemVerilog** for new RTL modules; preserve/reuse working Verilog where practical—do not rewrite working logic solely for style uniformity.
- Prioritize small, testable blocks, self-checking testbenches, and explicit timing constraints; separate warnings from errors.
- Make focused edits, verify with actual tool/test runs, and report measured numbers (ALMs, LABs, M20Ks, physical DSPs/188, worst-case slack/TNS).
- Distinguish facts from assumptions (`VERIFIED` / `ASSUMED` / `PROPOSED`) on hardware, schematics, and board state.

## Verified Canonical Baseline (`fpga/audio_video_board.qpf`)
- **Fit:** **42,916 / 46,800 ALMs (`92%`, `3,884` free; `4,661 / 4,680` LABs)**, **335 / 358 M20Ks (`94%`, `23` free)**, **122 / 188 DSP Blocks Needed (`65%`, `66` free)**, **7 / 11 IOPLLs**.
- **Signoff:** **0.000 ns TNS** across Setup, Hold, Recovery, and Removal (`+0.007 ns` @ 240 MHz, `+0.324 ns` @ 80 MHz, `+1.111/+1.239 ns` @ 155 MHz, `+2.792 ns` @ 74.17 MHz pixel, `+2.377 ns` @ 100 MHz HPS, `+5.996 ns` @ 40 MHz ADC, `0` unconstrained, **`0 / 34` High DRC**, `fpga/signoff.tcl` **PASS**).
- **Regression tests:** `scripts/run_sim.ps1` (35/35 production Questa + 162 Windows Python), `scripts/check_hps_software.ps1`, `scripts/check_linux_driver.sh` (6 C UBSan + 2 UAPI + 6 C++20 UBSan + native `.so` + 79 POSIX Python + 5 ARM64 `.ko` drivers with `W=1 -Werror`), `scripts/test_hdmi_pq_metrics.py` (5/5).
