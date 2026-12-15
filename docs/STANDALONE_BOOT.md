# DE25-Nano Standalone Cold-Boot & Provisioning (`ld-endgame`)

## Boot Chain Overview

1. **QSPI Flash (`MT25QU128`):** Holds the HPS-first configuration (`MSEL = 001` AS Fast: `SW5.1=OFF, SW5.2=ON, SW5.3=ON`) and Terasic legacy U-Boot SPL.
2. **microSD FAT Partition (`boot.scr.uimg`):** SPL loads factory `u-boot.itb`, which runs `boot.scr.uimg` to load the stock ARM64 Linux kernel (`6.12.11`) and device tree with the playback DMA overlay nodes. The original stock script is preserved as `boot-factory.scr.uimg`.
3. **Linux FPGA Manager (`endgame-fabric-trial.service`):** Verifies SHA-256 and loads `/lib/firmware/endgame-linux-trial-v1/playback.core.rbf` into the Agilex 5 fabric. Immediately upon FPGA configuration, HDMI displays **`ld-endgame`** and amber **`Booting...`** in the top-right corner.
4. **Runtime & Audio Services (`endgame-runtime.service`, `endgame-adc.service`):** Checks bridge health and CSR magic IDs, loads the verified kernel modules (`endgame_audio_return.ko`, `endgame_analog_dma.ko`, `endgame_rf_capture.ko`, `endgame_rf_dma.ko`), and starts live 40 MSPS ADC playback independently of Ethernet.
5. **Web Dashboard (`endgame-web.service`):** Waits for `eth0` IPv4, starts `hps/audio_web.py` on port `8080`, and updates OSD Row 3 so HDMI transitions atomically from **`Booting...`** to the live **`<ip>:8080`** web-interface address.

Persistent user preferences are stored under `/var/lib/ld-endgame/`; per-session status, logs, and temporary runtime staging live in RAM (`/run`).

---

## Verified Standalone Cold Boot (2026-12-14)

Physical power-cycle standalone cold boot with no JTAG interaction has been verified on DE25-Nano Rev B (`A5EB013BB23BE4SCS`):
- `SW5` = `OFF / ON / ON` (`MSEL = 001`, AS Fast) → SDM `CONFIG_STATUS = 0xC0000089` (`MSEL=AS_FAST_POR`, `CONF_DONE=1`, `INIT_DONE=1`, `SEU_ERROR=0`).
- `fpga0/state = operating`; all 4 systemd services (`endgame-fabric-trial`, `endgame-runtime`, `endgame-web`, `endgame-adc`) active; live ADC decoding running; `0` driver/FPGA errors in `dmesg`.
- Updating the FPGA fabric requires **only** replacing `/lib/firmware/endgame-linux-trial-v1/playback.core.rbf` (and regenerating `SHA256SUMS`) as long as the **HPS IO Hash** reported by `quartus_asm` is unchanged (no QSPI reflash needed).

---

## Factory Recovery

To restore the factory Terasic DE25-Nano boot path:
1. Program Terasic's stock `Demonstration/SoC_FPGA/GHRD/output_files/golden_top_hps.jic` to QSPI flash.
2. Restore `boot-factory.scr.uimg` as `boot.scr.uimg` on the microSD FAT partition.

---

## Local Dashboard & Optional HTTPS

- By default, `hps/audio_web.py` binds to `127.0.0.1` unless `--bind <addr>` is supplied. On the DE25-Nano appliance, `web.sh` binds to the board's `eth0` IPv4 address on port `8080`.
- When TLS certificates exist at `/etc/ld-endgame/dashboard.crt` and `/etc/ld-endgame/dashboard.key`, the dashboard serves HTTPS (`TLSv1.2+`) for `ldendgame` and `ldendgame.local` (advertised via Avahi).
- All state-changing POST endpoints validate both a per-boot `X-Endgame-Token` CSRF header and the request `Origin`.

---

## Distributable SD Image Hygiene

Before imaging a microSD card for distribution:
- Start from a clean root filesystem so personal SSH `authorized_keys`, passwords, logs, or RF captures are never present in unused blocks.
- Regenerate per-device machine ID, locally administered Ethernet MAC, SSH host keys, and optional self-signed HTTPS certificate on first boot.
- Keep `systemctl poweroff` before cutting power or JTAG-reconfiguring while DMA rings are active.
