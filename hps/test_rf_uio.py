"""Linux-only checks: reject wrong mappings before opening a hardware device."""
import unittest
from unittest.mock import patch

from hps.rf_uio import ReplayUIO


class BindingTests(unittest.TestCase):
    def test_wrong_bindings_never_open_device(self):
        expected = {'name': 'endgame-rf-replay', 'version': '1',
                    'maps/map0/name': 'rfp1-csr', 'maps/map0/addr': '0x20020000',
                    'maps/map0/size': '4096', 'maps/map0/offset': '0'}
        for key, wrong in [('name', 'generic'), ('version', '2'),
                           ('maps/map0/name', 'other'), ('maps/map0/addr', '0x20010000'),
                           ('maps/map0/size', '8192'), ('maps/map0/size', '64'),
                           ('maps/map0/offset', '4')]:
            values = dict(expected, **{key: wrong})
            def read(path, *args, **kwargs):
                return values[str(path).split('/uio0/')[1]]
            with self.subTest(key=key, wrong=wrong), \
                    patch('hps.rf_uio.platform.machine', return_value='aarch64'), \
                    patch('pathlib.Path.read_text', read), \
                    patch('hps.rf_uio.os.open') as opened:
                with self.assertRaises(ValueError):
                    ReplayUIO('/dev/uio0', 'unused.so')
                opened.assert_not_called()

    def test_register_bounds(self):
        for offset in range(0, 128, 4):
            ReplayUIO.check(offset)
        for offset in [-4, 1, 127, 128, 4092, True, 4.0]:
            with self.subTest(offset=offset), self.assertRaises(ValueError):
                ReplayUIO.check(offset)


if __name__ == '__main__':
    unittest.main()
