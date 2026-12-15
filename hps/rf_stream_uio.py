"""Exclusive two-region binding for the matched physical RFS1 streaming image."""
import fcntl
import mmap
import os
from pathlib import Path
import platform
import re
import sys
from hps.rf_stream_io import NativeStreamIO


class StreamUIO(NativeStreamIO):
    def __init__(self, device, library):
        if platform.machine() != 'aarch64' or sys.byteorder != 'little':
            raise RuntimeError('RFS1 requires little-endian ARM64 Linux')
        if not re.fullmatch(r'/dev/uio[0-9]+', str(device)):
            raise ValueError('expected /dev/uioN')
        sysfs = Path('/sys/class/uio')/Path(device).name
        if ((sysfs/'name').read_text().strip() != 'endgame-rf-stream'
                or (sysfs/'version').read_text().strip() != '1'):
            raise ValueError('RFS1 UIO identity mismatch')
        for i, address, name in ((0, 0x20020000, 'rfs1-csr'), (1, 0x40040000, 'rfs1-payload')):
            p = sysfs/f'maps/map{i}'
            if (int((p/'addr').read_text(), 0) != address
                    or int((p/'size').read_text(), 0) != 4096
                    or int((p/'offset').read_text(), 0) != 0
                    or (p/'name').read_text().strip() != name):
                raise ValueError('RFS1 UIO map mismatch')
        self.fd = os.open(device, os.O_RDWR | os.O_SYNC | os.O_CLOEXEC)
        self.maps = []
        try:
            fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            for i in range(2):
                self.maps.append(mmap.mmap(self.fd, 4096, flags=mmap.MAP_SHARED,
                                          prot=mmap.PROT_READ | mmap.PROT_WRITE, offset=i*4096))
            super().__init__(*self.maps, library)
        except BaseException:
            self.close()
            raise

    def close(self):
        for mapping in self.maps: mapping.close()
        self.maps.clear()
        os.close(self.fd)

    def __enter__(self): return self
    def __exit__(self, *args): self.close()
