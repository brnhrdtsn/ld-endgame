# Documentation Index (`ld-endgame`)

| Document | Description |
|---|---|
| [`HARDWARE_SETUP.md`](HARDWARE_SETUP.md) | Bill of materials, verified Domesday Duplicator `J102` ↔ DE25-Nano `JP1` (`GPIO_0`) pinout, Quartus build & HPS-first QSPI/RBF packaging, `SW5` switch settings, and ARM64 driver build commands. |
| [`STANDALONE_BOOT.md`](STANDALONE_BOOT.md) | Standalone QSPI + microSD cold-boot chain, systemd service flow, factory recovery, optional HTTPS dashboard setup, and distributable SD image hygiene. |
| [`gpio_header_map.csv`](gpio_header_map.csv) | Pin-level mapping table for DE25-Nano `JP1` (`GPIO_0`) and Domesday Duplicator `J102`. |
| [`auto-fan.md`](auto-fan.md) | Onboard TI `AMC6821` temperature-controlled cooling fan (`fpga/rtl/amc6821_fan.sv`) design notes. |
| [`../deploy/README.md`](../deploy/README.md) | Turnkey prebuilt DE25-Nano installation (`install.sh`), fabric upgrades, factory recovery, and release bundle packaging. |
| [`../fpga/README.md`](../fpga/README.md) | Canonical Quartus Prime Pro 26.1.1 FPGA project architecture, directory layout, and signoff commands. |
| [`../scripts/README.md`](../scripts/README.md) | Regression test runners and ROM/font generation scripts. |
