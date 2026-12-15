# Hardware Setup, Wiring & Flashing Guide (`ld-endgame`)

This guide covers the hardware bill of materials, verified Domesday Duplicator ADC wiring, FPGA build & bitstream packaging, QSPI flashing, and standalone cold boot on the **Terasic DE25-Nano Rev B**.

---

## 1. Bill of Materials

| Item | Specification | Notes |
|---|---|---|
| **FPGA SoC Board** | **Terasic DE25-Nano Rev B (B0)** | Must use Agilex 5 **`A5EB013BB23BE4SCS`** (JTAG ID `0x4362C0DD`). Do **not** use legacy `...E4S` bitstreams. |
| **RF ADC Board** | **Domesday Duplicator (DdD) ADC board v3.0.2** | 10-bit parallel @ 40 MSPS (`ADS825`). Neither the DE0-Nano nor FX3 board is required. |
| **Interconnect Cable** | Short 40-pin IDC ribbon cable / interposer (≤ 10 cm) | Connects DdD `J102` (underside female `DE0-Nano_GPIO0`) to DE25-Nano `JP1` (`GPIO_0`). Keep short and well-grounded for clean 40 MHz parallel sampling. |
| **LaserDisc Player** | Any NTSC LaserDisc player with an RF-output tap | Connect RF tap to the DdD ADC BNC input (75 Ω coax). |
| **Storage** | microSD card (≥ 16 GB) | Runs the Terasic DE25-Nano Ubuntu 22.04.3 ARM64 image (kernel `6.12.11`). |
| **Video & Audio Out** | Standard HDMI cable | Outputs 720p59.94 RGB video + synchronized 44.1 kHz / 48 kHz I2S HDMI audio (`ADV7513`). |
| **Network (Optional)** | Gigabit Ethernet cable (`eth0`) | Required for the web dashboard (port `8080`), Ethernet RF replay/recording, and ETHADC UDP streaming. Standalone live-ADC playback works without Ethernet. |

---

## 2. Verified ADC Pin Mapping (`DdD J102` ↔ `DE25-Nano JP1 / GPIO_0`)

All 10 parallel ADC data lines (`ADC_D[0..9]`), the 40 MHz `ADC_CLK` driven by the FPGA (`80 MHz / 2`), `+5V`, and `GND` map pin-for-pin between **DdD `J102`** (`DE0-Nano_GPIO0`) and **DE25-Nano `JP1`** (`GPIO_0`):

| Signal | DdD `J102` Pin | DE25 `JP1` Pin | DE25 Net | Agilex 5 Ball | Direction |
|---|---:|---:|---|---|---|
| `ADC_CLK` | 40 | 40 | `GPIO_0[35]` | `PIN_AL34` | FPGA → ADC (40 MHz) |
| `ADC_D[0]` | 39 | 39 | `GPIO_0[34]` | `PIN_AL37` | ADC → FPGA |
| `ADC_D[1]` | 38 | 38 | `GPIO_0[33]` | `PIN_AL31` | ADC → FPGA |
| `ADC_D[2]` | 37 | 37 | `GPIO_0[32]` | `PIN_AG31` | ADC → FPGA |
| `ADC_D[3]` | 36 | 36 | `GPIO_0[31]` | `PIN_V14` | ADC → FPGA |
| `ADC_D[4]` | 35 | 35 | `GPIO_0[30]` | `PIN_V19` | ADC → FPGA |
| `ADC_D[5]` | 34 | 34 | `GPIO_0[29]` | `PIN_R14` | ADC → FPGA |
| `ADC_D[6]` | 33 | 33 | `GPIO_0[28]` | `PIN_R19` | ADC → FPGA |
| `ADC_D[7]` | 32 | 32 | `GPIO_0[27]` | `PIN_AH19` | ADC → FPGA |
| `ADC_D[8]` | 31 | 31 | `GPIO_0[26]` | `PIN_H19` | ADC → FPGA |
| `ADC_D[9]` | 28 | 28 | `GPIO_0[25]` | `PIN_C19` | ADC → FPGA |
| `GND` | 12, 30 | 12, 30 | `GND` | — | Common ground |
| `+5V` | 11 | 11 | `VCC5P0` | — | Power to DdD (regulated onboard to 3.3 V by `LM1117-3.3`) |

> **Power & orientation caution:**
> - Double-check pin-1 orientation on both `J102` and `JP1` before applying power.
> - Do **not** feed a second independent +5 V supply into the DdD board (`J101`/`J202`) while powering it from `JP1` pin 11.
> - Pin 29 is unconnected on the DdD board (`NC`) — do not tie it to 3.3 V. Unused FX3 pins remain high-impedance on the FPGA.

---

## 3. Building the FPGA Bitstreams (Quartus Prime Pro 26.1.1)

See [`fpga/README.md`](../fpga/README.md) for full details. From `fpga/`:

```powershell
# 1. Generate vendor IP and compile the full design
quartus_ipgenerate audio_video_board
quartus_sh --flow compile audio_video_board

# 2. Verify post-fit ADC I/O, clock timing, and CDC signoff
quartus_sta -t signoff.tcl
```

### Packaging HPS-First Boot Files (`playback.core.rbf` + `ld-endgame.hps.jic`)

For standalone QSPI + Linux FPGA Manager boot, re-assemble the routed `final` snapshot with `HPS_INITIALIZATION "HPS FIRST"` (no re-fit required, ~20 s), then split with `quartus_pfg` using the Terasic DE25-Nano legacy U-Boot SPL (`u-boot-spl-dtb.hex` from the DE25-Nano GHRD/BSP):

```powershell
# Temporarily append HPS_INITIALIZATION "HPS FIRST" to audio_video_board.qsf, run:
quartus_asm --read_settings_files=on --write_settings_files=off audio_video_board -c audio_video_board
# (Then revert audio_video_board.qsf back to default)

# Attach SPL and generate HPS-first SOF + split HPS/Core RBFs:
quartus_pfg -c -o hps_path=<path-to-u-boot-spl-dtb.hex> output_files/audio_video_board.sof playback_hps_auto.sof
quartus_pfg -c playback_hps_auto.sof playback.rbf -o hps=1
# Produces playback.hps.rbf (HPS IO) and playback.core.rbf (FPGA fabric for Linux FPGA Manager)

# Generate QSPI flash image (only needed on first install or if HPS IO hash changes):
quartus_pfg -c output_files/audio_video_board.sof ld-endgame.jic `
  -o device=MT25QU128 -o flash_loader=A5EB013BB23BE4SCS `
  -o hps_path=<path-to-u-boot-spl-dtb.hex> -o mode=ASX4 -o hps=1
```

---

## 4. QSPI Flashing & `SW5` Configuration Switches

1. **Program QSPI flash** over USB-Blaster (with `SW5` in JTAG mode: `SW5.1=OFF, SW5.2=OFF, SW5.3=OFF`):
   - **Never** JTAG-reconfigure the FPGA while HPS Linux DMA rings are live; run `systemctl poweroff` on the board first.
   - Program `ld-endgame.hps.jic` to the onboard `MT25QU128` QSPI flash using Quartus Programmer.
2. **Set `SW5` for standalone AS Fast (QSPI) cold boot** (`MSEL = 001`; on DE25-Nano, `OFF = 1` and `ON = 0`):

| Switch | JTAG Mode (`MSEL=111`) | Standalone QSPI Boot (`MSEL=001`, AS Fast) |
|---|---|---|
| `SW5.1` (`MSEL[0]`) | OFF | **OFF** |
| `SW5.2` (`MSEL[1]`) | OFF | **ON** |
| `SW5.3` (`MSEL[2]`) | OFF | **ON** |
| `SW5.4` | Unused | Unused |

3. **Power cycle:** With `SW5` set to `OFF / ON / ON`, the DE25-Nano boots standalone from QSPI + microSD without a USB cable attached.
   - As soon as Linux loads `playback.core.rbf` into the FPGA (~25 s), HDMI shows **`ld-endgame` / `Booting...`** in the top-right corner.
   - Once Ethernet and the web dashboard come up, **`Booting...`** automatically switches to the board's live IPv4 address and port (e.g. **`192.168.1.42:8080`**).

---

## 5. Building ARM64 Kernel Drivers & Userspace Audio Services

On a Linux / WSL host with the pinned Terasic DE25-Nano kernel tree (`hps/linux/de25-bsp.json`) and `aarch64-none-linux-gnu-`:

```sh
# Build all 5 ARM64 kernel modules with W=1 -Werror + run all C/C++ UBSan & POSIX tests
KDIR=/path/to/linux-6.12.11 ARCH=arm64 CROSS_COMPILE=aarch64-none-linux-gnu- \
  bash scripts/check_linux_driver.sh
```

Copy the resulting `.ko` modules (`endgame_audio_return.ko`, `endgame_analog_dma.ko`, `endgame_rf_capture.ko`, `endgame_rf_dma.ko`), `playback.core.rbf`, and `hps/*.py` onto the DE25-Nano microSD card. See [`docs/STANDALONE_BOOT.md`](STANDALONE_BOOT.md) for the systemd boot flow, SD layout (`/lib/firmware/endgame-linux-trial-v1/` and `/opt/endgame-boot/`), and first-boot identity provisioning.
