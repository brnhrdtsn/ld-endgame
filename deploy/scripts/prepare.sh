#!/bin/sh
set -eu
test "$(cat /sys/class/fpga_manager/fpga0/state)" = operating
test "$(cat /sys/kernel/config/device-tree/overlays/endgame-playback/status)" = applied
python3 - <<'PY'
import mmap, struct
with open('/dev/mem', 'rb', buffering=0) as device:
    def word(addr):
        with mmap.mmap(device.fileno(), 4096, flags=mmap.MAP_SHARED, prot=mmap.PROT_READ, offset=addr & ~4095) as page:
            return struct.unpack_from('<I', page, addr % 4096)[0]
    if word(0x10d1102c) & 15 or not word(0x10d1214c) & 1:
        raise SystemExit('Playback bridge not released')
    for addr, expected in [(0x20021000, 0x31545355), (0x20022000, 0x41435431),
                           (0x20023040, 0x31454352), (0x20023044, 0x10000),
                           (0x20023018, 0x40), (0x20023028, 0)]:
        if word(addr) != expected:
            raise SystemExit(f'Unexpected playback device at {addr:#x}')
PY
cd /opt/endgame-boot
sha256sum -c runtime.sha256
mount -o remount,size=320M /run
tar xzf runtime.tar.gz -C /run
ln -sf /var/lib/ld-endgame/settings.json /run/endgame-ui/settings.json
cp /var/lib/ld-endgame/session-seed /run/endgame-ui/playback.session
cd /run/endgame-efm
insmod ./endgame_audio_return.ko
insmod ./endgame_analog_dma.ko cached_ring=1
insmod ./dw-axi-dmac-platform.ko
insmod ./endgame_rf_dma.ko
sh /opt/endgame-boot/bind-rf.sh
