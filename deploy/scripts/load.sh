#!/bin/sh
set -eu
cd /lib/firmware/endgame-linux-trial-v1
grep -qw 'endgame.fabric_trial=1' /proc/cmdline
sha256sum -c SHA256SUMS
PERSONA="ntsc"
if [ -r /var/lib/ld-endgame/persona ]; then
    CANDIDATE=$(tr -d '\r\n ' < /var/lib/ld-endgame/persona)
    case "$CANDIDATE" in
        ''|*[!a-z0-9_-]*) ;;
        *) PERSONA="$CANDIDATE" ;;
    esac
fi
if [ -d personas ] && grep -Eq ' [ *]personas/' SHA256SUMS; then
    if [ ! -f "personas/${PERSONA}.core.rbf" ] || ! grep -Eq " [ *]personas/${PERSONA}\.core\.rbf$" SHA256SUMS; then
        echo "Warning: persona '${PERSONA}' not installed or unverified, falling back to ntsc" >&2
        PERSONA="ntsc"
    fi
    if [ -f "personas/${PERSONA}.core.rbf" ] && grep -Eq " [ *]personas/${PERSONA}\.core\.rbf$" SHA256SUMS; then
        ln -sfn "personas/${PERSONA}.core.rbf" playback.core.rbf.new
        mv -f playback.core.rbf.new playback.core.rbf
    fi
else
    PERSONA="ntsc"
fi
printf '%s\n' "$PERSONA" > /run/endgame-persona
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
echo "Linux FPGA Manager configured the ld-endgame fabric (persona=${PERSONA})"
