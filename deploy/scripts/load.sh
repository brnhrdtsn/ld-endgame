#!/bin/sh
set -eu
cd /lib/firmware/endgame-linux-trial-v1
grep -qw 'endgame.fabric_trial=1' /proc/cmdline
sha256sum -c SHA256SUMS
modprobe stratix10-soc
modprobe of-fpga-region
region=/sys/firmware/devicetree/base/fpga-region
test "$(readlink -f /sys/class/fpga_region/region0/of_node)" = "$region"
test "$(cat /sys/class/fpga_manager/fpga0/name)" = 'Stratix10 SOC FPGA Manager'
test ! -e /dev/endgame-analog-dma
test ! -e /dev/endgame-rf-capture
test ! -e /dev/endgame-audio-return
overlay=/sys/kernel/config/device-tree/overlays/endgame-playback
mkdir "$overlay"
cat playback.dtbo > "$overlay/dtbo"
test "$(cat "$overlay/status")" = applied
test "$(cat /sys/class/fpga_manager/fpga0/state)" = operating
echo 'Linux FPGA Manager configured the ld-endgame fabric'
