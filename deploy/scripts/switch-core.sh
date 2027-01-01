#!/bin/sh
set -eu

if [ $# -ne 1 ]; then
    echo "ERROR: usage: $0 <core-name>" >&2
    exit 2
fi

TARGET="$1"
case "$TARGET" in
    ''|*[!a-z0-9_-]*)
        echo "ERROR: invalid FPGA core name: $TARGET" >&2
        exit 2
        ;;
esac

FW_DIR="/lib/firmware/endgame-linux-trial-v1"
STATE_DIR="/var/lib/ld-endgame"
LOCK_FILE="/run/endgame-core-switch.lock"
OVERLAY="/sys/kernel/config/device-tree/overlays/endgame-playback"

# Serialize all live switches via flock
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "BUSY: another FPGA core switch is already in progress" >&2
    exit 73
fi

cd "$FW_DIR"
REL="cores/${TARGET}.core.rbf"
if [ ! -f "$REL" ] || ! grep -Eq " [ *]cores/${TARGET}\.core\.rbf$" SHA256SUMS; then
    echo "ERROR: FPGA core '$TARGET' is not installed or not listed in SHA256SUMS" >&2
    exit 2
fi

# Verify target core SHA-256 fail-closed before touching live services
EXPECTED_LINE=$(grep -E " [ *]cores/${TARGET}\.core\.rbf$" SHA256SUMS | head -n 1)
printf '%s\n' "$EXPECTED_LINE" | sha256sum -c - >/dev/null

# Refuse to interrupt an active Ethernet replay stream or external RF recording
if [ -r /sys/module/endgame_rf_dma/refcnt ]; then
    if [ "$(cat /sys/module/endgame_rf_dma/refcnt)" -gt 0 ]; then
        echo "BUSY: Ethernet RF replay stream is active" >&2
        exit 73
    fi
fi

WAS_ADC=0
WAS_ETHADC=0
if systemctl is-active --quiet endgame-adc.service 2>/dev/null; then
    WAS_ADC=1
fi
if systemctl is-active --quiet endgame-ethadc.service 2>/dev/null; then
    WAS_ETHADC=1
fi

if [ "$WAS_ETHADC" -eq 0 ] && [ -r /sys/module/endgame_rf_capture/refcnt ]; then
    if [ "$(cat /sys/module/endgame_rf_capture/refcnt)" -gt 0 ]; then
        echo "BUSY: RF capture recording is active" >&2
        exit 73
    fi
fi

rollback_pre_reconfig() {
    echo "STEP:rollback"
    cd /run/endgame-efm 2>/dev/null || true
    if [ ! -d /sys/module/endgame_audio_return ] && [ -f /run/endgame-efm/endgame_audio_return.ko ]; then
        insmod /run/endgame-efm/endgame_audio_return.ko 2>/dev/null || true
    fi
    if [ ! -d /sys/module/endgame_analog_dma ] && [ -f /run/endgame-efm/endgame_analog_dma.ko ]; then
        insmod /run/endgame-efm/endgame_analog_dma.ko cached_ring=1 2>/dev/null || true
    fi
    if [ ! -d /sys/module/endgame_rf_dma ] && [ -f /run/endgame-efm/endgame_rf_dma.ko ]; then
        insmod /run/endgame-efm/endgame_rf_dma.ko 2>/dev/null || true
    fi
    if [ ! -d /sys/module/endgame_rf_capture ] && [ -f /opt/endgame-boot/bind-rf.sh ]; then
        sh /opt/endgame-boot/bind-rf.sh >/dev/null 2>&1 || true
    fi
    if [ "$WAS_ADC" -eq 1 ]; then
        systemctl start endgame-adc.service 2>/dev/null || true
    fi
    if [ "$WAS_ETHADC" -eq 1 ]; then
        systemctl start endgame-ethadc.service 2>/dev/null || true
    fi
}

echo "STEP:stopping"
systemctl stop endgame-adc.service endgame-ethadc.service 2>/dev/null || true

echo "STEP:unloading"
# If a prior Ethernet RF replay finished or cleanly aborted (RFS1 status 0x78/0x76),
# invoke the sanctioned RST1 epoch reset (cmd=4) via endgame_rf_dma before rmmod.
# Hardware refuses cmd=4 if any AXI io_error or pinned DMA exists (fail-closed).
if [ -c /dev/endgame-rf-dma ] && [ -d /sys/module/endgame_rf_dma ]; then
    if ! python3 - <<'PY'
import fcntl, os, struct
READ, WRITE = 0xc0085200, 0x40085201
fd = os.open('/dev/endgame-rf-dma', os.O_RDWR | os.O_CLOEXEC | os.O_NOFOLLOW)
try:
    def r32(off):
        b = bytearray(struct.pack('<II', off, 0))
        fcntl.ioctl(fd, READ, b, True)
        return struct.unpack('<II', b)[1]
    st = r32(4)
    if (st & 0x177) != 0 or (st & 8) == 0:
        if r32(48) == 0x52535431 and (st & 0x40) and (st & 0x16):
            fcntl.ioctl(fd, WRITE, struct.pack('<II', 24, 4))
finally:
    os.close(fd)
PY
    then
        echo "REBOOT_REQUIRED: RFS1 replay engine could not reset cleanly before unload" >&2
        rollback_pre_reconfig
        exit 75
    fi
fi

for mod in endgame_rf_capture endgame_rf_dma endgame_analog_dma endgame_audio_return; do
    if [ -d "/sys/module/${mod}" ]; then
        if ! rmmod "$mod" 2>/dev/null; then
            sleep 0.25
            if ! rmmod "$mod" 2>/dev/null; then
                echo "REBOOT_REQUIRED: could not unload ${mod} (busy or quarantined DMA ring)" >&2
                rollback_pre_reconfig
                exit 75
            fi
        fi
    fi
done

# Fail-closed hardware DMA quiescence check before overlay removal
if ! python3 - <<'PY'
import mmap, struct
with open('/dev/mem', 'rb', buffering=0) as f:
    def w(a):
        with mmap.mmap(f.fileno(), 4096, flags=mmap.MAP_SHARED, prot=mmap.PROT_READ, offset=a & ~4095) as m:
            return struct.unpack_from('<I', m, a % 4096)[0]
    rf = w(0x20023018)
    an = w(0x20021004)
    af = w(0x20021030)
    rfs1 = w(0x20020004)
    if (rf & 47) != 0 or (rf & 64) == 0:
        raise SystemExit(f'RF_CAP not idle: {hex(rf)}')
    if (an & 4) == 0 or (an & 256) != 0 or (af & 2) != 0:
        raise SystemExit(f'ANALOG_DMA not quiesced: {hex(an)} {hex(af)}')
    if (rfs1 & 0x177) != 0 or (rfs1 & 8) == 0:
        raise SystemExit(f'RFS1 not idle: {hex(rfs1)}')
PY
then
    echo "REBOOT_REQUIRED: FPGA DMA engines did not confirm quiescence" >&2
    rollback_pre_reconfig
    exit 75
fi

echo "STEP:programming"
if [ -d "$OVERLAY" ]; then
    rmdir "$OVERLAY"
fi
ln -sfn "$REL" playback.core.rbf.new
mv -f playback.core.rbf.new playback.core.rbf
mkdir "$OVERLAY"
cat playback.dtbo > "$OVERLAY/dtbo"
test "$(cat "$OVERLAY/status")" = applied
test "$(cat /sys/class/fpga_manager/fpga0/state)" = operating

python3 - <<'PY'
import mmap, struct
with open('/dev/mem', 'rb', buffering=0) as f:
    def w(a):
        with mmap.mmap(f.fileno(), 4096, flags=mmap.MAP_SHARED, prot=mmap.PROT_READ, offset=a & ~4095) as m:
            return struct.unpack_from('<I', m, a % 4096)[0]
    if (w(0x10d1102c) & 15) != 0 or (w(0x10d1214c) & 1) == 0:
        raise SystemExit('Playback bridge not released after reconfig')
    for addr, expected in [
        (0x20021000, 0x31545355),
        (0x20022000, 0x41435431),
        (0x20023040, 0x31454352),
        (0x20023044, 0x10000),
        (0x20023018, 0x40),
        (0x20023028, 0),
    ]:
        val = w(addr)
        if val != expected:
            raise SystemExit(f'Unexpected CSR at {hex(addr)}: {hex(val)} != {hex(expected)}')
PY

echo "STEP:binding"
mkdir -p "$STATE_DIR"
printf '%s\n' "$TARGET" > "$STATE_DIR/fpga-core.tmp"
mv -f "$STATE_DIR/fpga-core.tmp" "$STATE_DIR/fpga-core"
printf '%s\n' "$TARGET" > /run/endgame-fpga-core.tmp
mv -f /run/endgame-fpga-core.tmp /run/endgame-fpga-core

cd /run/endgame-efm
insmod ./endgame_audio_return.ko
insmod ./endgame_analog_dma.ko cached_ring=1
insmod ./endgame_rf_dma.ko
sh /opt/endgame-boot/bind-rf.sh >/dev/null

echo "STEP:starting"
if [ "$WAS_ADC" -eq 1 ]; then
    systemctl start endgame-adc.service
fi
if [ "$WAS_ETHADC" -eq 1 ]; then
    systemctl start endgame-ethadc.service
fi

echo "DONE:${TARGET}"
