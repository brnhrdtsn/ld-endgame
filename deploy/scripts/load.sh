#!/bin/sh
set -eu
cd /lib/firmware/endgame-linux-trial-v1
grep -qw 'endgame.fabric_trial=1' /proc/cmdline
sha256sum -c SHA256SUMS
FPGA_CORE="ntsc"
if [ -r /var/lib/ld-endgame/fpga-core ]; then
    CANDIDATE=$(tr -d '\r\n ' < /var/lib/ld-endgame/fpga-core)
    case "$CANDIDATE" in
        ''|*[!a-z0-9_-]*) ;;
        *) FPGA_CORE="$CANDIDATE" ;;
    esac
fi
if [ -d cores ] && grep -Eq ' [ *]cores/' SHA256SUMS; then
    if [ ! -f "cores/${FPGA_CORE}.core.rbf" ] || ! grep -Eq " [ *]cores/${FPGA_CORE}\.core\.rbf$" SHA256SUMS; then
        echo "Warning: FPGA core '${FPGA_CORE}' not installed or unverified, falling back to ntsc" >&2
        FPGA_CORE="ntsc"
    fi
    if [ -f "cores/${FPGA_CORE}.core.rbf" ] && grep -Eq " [ *]cores/${FPGA_CORE}\.core\.rbf$" SHA256SUMS; then
        ln -sfn "cores/${FPGA_CORE}.core.rbf" playback.core.rbf.new
        mv -f playback.core.rbf.new playback.core.rbf
    fi
else
    FPGA_CORE="ntsc"
fi
printf '%s\n' "$FPGA_CORE" > /run/endgame-fpga-core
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
echo "Linux FPGA Manager configured the ld-endgame fabric (core=${FPGA_CORE})"
