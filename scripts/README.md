# Scripts Directory (`ld-endgame`)

Active regression, verification, and asset-generation scripts:

| Script | Platform | Purpose |
|---|---|---|
| `run_sim.ps1` | Windows (PowerShell + Questa FSE) | Runs all **44 production `fpga/rtl/` self-checking Questa testbenches** and all active Windows HPS/host Python unit tests. |
| `check_hps_software.ps1` | Windows (PowerShell + Python 3) | Runs all **192 Windows-compatible `hps.*`, `host.*`, and `deploy.*` Python unit tests** (stdlib-only). |
| `check_linux_driver.sh` | Linux / WSL (`gcc`, `g++`, `python3`) | Runs 6 C driver/ring UBSan suites, 2 UAPI header checks, 7 C++20 audio/DMA UBSan suites, native `.so` builds + 108 POSIX Python tests, and (when `KDIR` is set) `W=1 -Werror` out-of-tree ARM64 kernel module builds. |
| `hdmi_pq_metrics.py` | Windows / Linux (`numpy`, `Pillow`) | Offline HDMI picture-quality, motion, IVTC, BWDIF, and DNR measurement metrics. |
| `test_hdmi_pq_metrics.py` | Windows / Linux (`numpy`, `Pillow`) | Unit tests for `hdmi_pq_metrics.py` (`5` tests). |
| `generate_osd_font.py` | Python 3 | Regenerates the original 8×16 bitmap font ROM (`fpga/data/osd_font_8x16.hex`). |
| `generate_tbc_wls_rom.py` | Python 3 (`numpy`) | Regenerates the 256-phase × 32-tap weighted least-squares TBC group-delay ROM (`fpga/data/coefficients.bin`). |
