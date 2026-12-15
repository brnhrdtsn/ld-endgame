import ctypes
import struct
import unittest
from unittest.mock import Mock, patch
from hps.rf_stream_dma import StreamDMA, BANK_BYTES, READ, WRITE


class DMABindingTests(unittest.TestCase):
    def setUp(self):
        self.io = StreamDMA.__new__(StreamDMA)
        self.io.fd = 17
        self.io.buffer = ctypes.create_string_buffer(BANK_BYTES)
        self.io.lib = Mock()
        self.io.lib.rf_stream_unpack.return_value = 0

    def test_bad_payload_never_writes(self):
        with patch('os.write') as write:
            for payload in (b'', b'12345', bytearray(20), bytes(2600020)):
                with self.assertRaises(ValueError): self.io.write_lds(payload)
            write.assert_not_called()
            self.io.lib.rf_stream_unpack.assert_not_called()

    def test_full_bank_and_tail_extent(self):
        with patch('os.write', side_effect=lambda fd, data: len(data)) as write:
            for packed, unpacked in ((20, 32), (1600, 2560), (2600000, 4160000)):
                self.io.write_lds(bytes(packed))
                self.assertEqual(len(write.call_args.args[1]), unpacked)
                self.assertEqual(write.call_args.args[0], 17)

    def test_packed_bytes_and_guard(self):
        self.io.read32 = Mock(side_effect=[0, 0x88])
        with self.assertRaises(RuntimeError): self.io.enable_packed()
        self.io.read32 = Mock(side_effect=[0x4c445031, 0x88, 1, 0xc8])
        self.io.write32 = Mock()
        self.io.enable_packed()
        self.io.write32.assert_called_once_with(56, 1)
        for size in (20,40,60,80,2600000):
            payload = bytes((i*37)%256 for i in range(size))
            with patch('os.write', side_effect=lambda fd, data: len(data)) as write:
                self.io.write_lds(payload)
                raw = bytes(write.call_args.args[1])
                self.assertEqual(raw[:size], payload)
                self.assertEqual(raw[size:], bytes((-size)%16))
            self.io.lib.rf_stream_unpack.assert_not_called()
        for status in (0, 1, 0x48, 0x108):
            self.io.read32 = Mock(side_effect=[0x4c445031, status])
            with self.assertRaises(RuntimeError): self.io.enable_packed()

    def test_prepared_format_rejection(self):
        from hps.efm_rf_prefetch import Prepared, PreparedDMA
        io=PreparedDMA.__new__(PreparedDMA);io.fd=17
        p=Prepared();p.length=40;p.raw=bytes(64)
        with patch('os.write',side_effect=lambda fd,data:len(data)) as write:
            io.write_lds(p)
            io.packed=True
            with self.assertRaises(ValueError):io.write_lds(p)
            p.raw=bytes(48);io.write_lds(p)
            self.assertEqual(write.call_count,2)

    def test_short_write_not_retried(self):
        with patch('os.write', return_value=16) as write:
            with self.assertRaises(RuntimeError): self.io.write_lds(bytes(20))
            write.assert_called_once()
        self.io.lib.rf_stream_unpack.return_value = -1
        with patch('os.write') as write:
            with self.assertRaises(RuntimeError): self.io.write_lds(bytes(20))
            write.assert_not_called()

    def test_ioctl_bounds_and_layout(self):
        with patch('fcntl.ioctl') as ioctl:
            self.io.write32(24, 3)
            ioctl.assert_called_once_with(17, WRITE, struct.pack('<II', 24, 3))
            for offset in (-4, 0, 4, 25, 28, 4096):
                with self.assertRaises(ValueError): self.io.write32(offset, 1)
            for offset in (-4, 1, 60):
                with self.assertRaises(ValueError): self.io.read32(offset)
        def read(fd, cmd, data, mutate):
            self.assertEqual((fd, cmd, mutate), (17, READ, True))
            self.assertEqual(struct.unpack('<II', data), (4, 0))
            data[:] = struct.pack('<II', 4, 0x88)
        with patch('fcntl.ioctl', side_effect=read):
            self.assertEqual(self.io.read32(4), 0x88)


if __name__ == '__main__': unittest.main()
