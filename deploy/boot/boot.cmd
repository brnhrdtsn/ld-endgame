echo Starting ld-endgame SD boot
fatload mmc 0:1 ${kernel_addr_r} Image || exit
fatload mmc 0:1 ${fdt_addr_r} socfpga_agilex5_de25_nano.dtb || exit
fdt addr ${fdt_addr_r} || exit
fdt resize 1000 || exit
fdt mknode / bus@20000000 || exit
fdt set /bus@20000000 compatible simple-bus || exit
fdt set /bus@20000000 \#address-cells <1> || exit
fdt set /bus@20000000 \#size-cells <1> || exit
fdt set /bus@20000000 ranges <0 0 0x20000000 0x20000000> || exit
fdt set /bus@20000000 dma-ranges <0x80000000 0 0x80000000 0x80000000> || exit
fdt mknode /bus@20000000 analog@21000 || exit
fdt set /bus@20000000/analog@21000 compatible endgame,analog-timed-dma-1.0 || exit
fdt set /bus@20000000/analog@21000 reg <0x21000 0x100> || exit
fdt set /bus@20000000/analog@21000 status okay || exit
fdt mknode /bus@20000000 audio@22000 || exit
fdt set /bus@20000000/audio@22000 compatible endgame,audio-return-1.0 || exit
fdt set /bus@20000000/audio@22000 reg <0x22000 0x80> || exit
fdt set /bus@20000000/audio@22000 status okay || exit
fdt print /bus@20000000 || exit
fdt mknode /bus@20000000 rf@23000 || exit
fdt set /bus@20000000/rf@23000 compatible endgame,rf-capture-dma-1.0 || exit
fdt set /bus@20000000/rf@23000 reg <0x23000 0x80> || exit
fdt set /bus@20000000/rf@23000 interrupts <0 0x13 4> || exit
fdt set /bus@20000000/rf@23000 interrupt-parent <3> || exit
fdt print /bus@20000000/rf@23000 || exit
setenv bootargs console=ttyS0,115200 root=/dev/mmcblk0p2 rw rootwait endgame.fabric_trial=1 systemd.wants=endgame-adc.service systemd.wants=endgame-web.service
booti ${kernel_addr_r} - ${fdt_addr_r}
