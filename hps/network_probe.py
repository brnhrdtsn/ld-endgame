"""Read-only Linux inventory before Ethernet replay. No FPGA/bridge access."""
import json
from pathlib import Path
import platform
import shutil
import subprocess
import sys


def read(path):
    try:
        return Path(path).read_text().strip('\x00\n ')
    except OSError:
        return None


def inventory():
    if sys.platform != 'linux':
        raise RuntimeError('run this probe on the DE25 Linux console')
    interfaces = {}
    for path in Path('/sys/class/net').iterdir():
        interfaces[path.name] = {key: read(path / key) for key in ('operstate', 'carrier', 'speed', 'duplex', 'address')}
    addresses = None
    if shutil.which('ip'):
        result = subprocess.run(['ip', '-j', 'address', 'show'], capture_output=True, text=True, timeout=5)
        if result.returncode == 0:
            addresses = json.loads(result.stdout)
    return dict(board_model=read('/proc/device-tree/model'), architecture=platform.machine(),
                kernel=platform.release(), python=platform.python_version(),
                interfaces=interfaces, addresses=addresses, fpga_access=False,
                memory=read('/proc/meminfo'), tmp_free_bytes=shutil.disk_usage('/tmp').free)


if __name__ == '__main__':
    print(json.dumps(inventory(), indent=2))
