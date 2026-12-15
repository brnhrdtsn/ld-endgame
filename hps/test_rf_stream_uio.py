import unittest
from unittest.mock import patch
from hps.rf_stream_uio import StreamUIO


class BindingTests(unittest.TestCase):
    def test_wrong_bindings_never_open(self):
        expected={'name':'endgame-rf-stream','version':'1'}
        for i,addr,name in ((0,0x20020000,'rfs1-csr'),(1,0x40040000,'rfs1-payload')):
            expected.update({f'maps/map{i}/addr':hex(addr),f'maps/map{i}/size':'4096',
                             f'maps/map{i}/offset':'0',f'maps/map{i}/name':name})
        for key in expected:
            values=dict(expected); values[key]='0' if key.endswith(('addr','size','offset')) else 'wrong'
            if key.endswith('offset'): values[key]='4'
            def read(path,*args,**kwargs):return values[str(path).split('/uio0/')[1]]
            with self.subTest(key=key),patch('hps.rf_stream_uio.platform.machine',return_value='aarch64'), \
                 patch('pathlib.Path.read_text',read),patch('hps.rf_stream_uio.os.open') as opened:
                with self.assertRaises(ValueError):StreamUIO('/dev/uio0','unused.so')
                opened.assert_not_called()


if __name__=='__main__':unittest.main()
