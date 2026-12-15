#!/bin/sh
set -eu
test "$(uname -r)" = 6.12.11-gd7d192a9ddd9
sha256sum -c /opt/endgame-boot/rf-capture.sha256
python3 - <<'PY'
from pathlib import Path
import struct
n = Path('/proc/device-tree/bus@20000000/rf@23000')
assert (n / 'compatible').read_bytes() == b'endgame,rf-capture-dma-1.0\0'
assert struct.unpack('>2I', (n / 'reg').read_bytes()) == (0x23000, 128)
assert struct.unpack('>3I', (n / 'interrupts').read_bytes()) == (0, 19, 4)
assert struct.unpack('>4I', (n.parent / 'dma-ranges').read_bytes()) == (0x80000000, 0, 0x80000000, 0x80000000)
PY
if [ ! -d /sys/module/endgame_rf_capture ]; then
    insmod /run/endgame_rf_capture.ko
fi
dmesg | grep -F 'RF capture DMA ring=' | tail -1
test -c /dev/endgame-rf-capture
python3 - <<'PY'
import re, subprocess
from pathlib import Path
m = re.findall(r'RF capture DMA ring=(?:0x)?([0-9a-fA-F]+) bytes=(\d+)', subprocess.check_output(['dmesg'], text=True))
base, n = int(m[-1][0], 16), int(m[-1][1])
assert base % 4096 == 0 and n == 4 * 1024 * 1024 and 0x80100000 <= base and base + n <= 0xc0000000, (hex(base), n)
ram = [(int(a, 16), int(b, 16)) for a, b in re.findall(r'^([0-9a-f]+)-([0-9a-f]+) : System RAM$', Path('/proc/iomem').read_text(), re.M)]
assert any(a <= base and base + n - 1 <= b for a, b in ram), ram
irq = next(l for l in Path('/proc/interrupts').read_text().splitlines() if 'endgame-rf-capture' in l)
assert re.search(r'\b51\s+Level\b', irq), irq
print('RING', hex(base), hex(base + n - 1), irq)
PY
