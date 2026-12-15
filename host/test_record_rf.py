import hashlib
import io
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch
from types import SimpleNamespace
import json
import socket
from host.record_rf import CaptureDiskWriter, build_ssh_command, parse_duration_seconds, record
from host.rf_capture_wire import Frame, START, DATA, END, HARDWARE, encode, CaptureError

class DiskWriterTests(unittest.TestCase):
    def test_slow_disk_leaves_reader_free_and_preserves_every_byte(self):
        entered=threading.Event()
        release=threading.Event()
        class SlowFile(io.BytesIO):
            def write(self, data):
                entered.set()
                if not release.wait(5):
                    raise TimeoutError('reader stalled behind first write')
                return super().write(data)
        sink=SlowFile()
        block=bytes(range(256))*1024
        with CaptureDiskWriter(sink) as writer:
            for i in range(256):
                writer.write(bytes([i])+block)
                if i==32:
                    self.assertTrue(entered.wait(2))
            self.assertGreater(writer.peak_queued_chunks,1)
            release.set()
        digest=hashlib.sha256()
        for i in range(256):
            digest.update(bytes([i])+block)
        self.assertEqual(hashlib.sha256(sink.getbuffer()).digest(),digest.digest())

    def test_real_socket_file_completion_and_gap(self):
        for clean in (True,False):
            with self.subTest(clean=clean),tempfile.TemporaryDirectory() as tmp,socket.socket() as listener:
                listener.bind(('127.0.0.1',0))
                listener.listen()
                payload=b'abcde'
                def transmit():
                    with listener.accept()[0] as c:
                        for f in (Frame(START,HARDWARE,1,0,500,40_000_000),
                                  Frame(DATA,HARDWARE,1,1,500,40_000_000,4,payload)):
                            c.sendall(encode(f))
                        if clean:
                            c.sendall(encode(Frame(END,HARDWARE,1,2,504,40_000_000)))
                thread=threading.Thread(target=transmit)
                thread.start()
                dest=Path(tmp)/'side-a.lds'
                args=SimpleNamespace(output=dest,stop_file=None,ssh_config='dummy',board='dummy')
                try:
                    with patch('host.record_rf.subprocess.Popen') as popen:
                        proc=popen.return_value.__enter__.return_value
                        proc.stdout=io.BytesIO(json.dumps(dict(host='127.0.0.1',port=listener.getsockname()[1])).encode())
                        proc.wait.return_value=0
                        if clean:
                            self.assertEqual(record(args)['samples'],4)
                            self.assertEqual(dest.read_bytes(),payload)
                            self.assertEqual(list(Path(tmp).iterdir()),[dest])
                        else:
                            with self.assertRaises(CaptureError): record(args)
                            self.assertFalse(dest.exists())
                            self.assertEqual(Path(str(dest)+'.partial').read_bytes(),payload)
                finally:
                    thread.join(3)

    def test_disk_failure_propagates(self):
        class Full:
            def write(self, data):
                raise OSError('disk full')
        with self.assertRaisesRegex(OSError,'disk full'):
            with CaptureDiskWriter(Full(),chunk_bytes=1,chunks=1) as writer:
                for _ in range(20): writer.write(b'a')

    def test_ssh_command_and_duration_parsing(self):
        cmd_default = build_ssh_command('root@ldendgame.local')
        self.assertNotIn('-F', cmd_default)
        self.assertEqual(cmd_default[-2:], ['root@ldendgame.local', 'sh /run/rf_gui_stream.sh'])
        cmd_cfg = build_ssh_command('ld-endgame', ssh_config=Path('de25.conf'), remote_cmd='custom')
        self.assertEqual(cmd_cfg[:3], ['ssh', '-F', 'de25.conf'])
        self.assertEqual(cmd_cfg[-2:], ['ld-endgame', 'custom'])
        self.assertAlmostEqual(parse_duration_seconds('12.5'), 12.5)
        self.assertAlmostEqual(parse_duration_seconds('01:30'), 90.0)
        self.assertAlmostEqual(parse_duration_seconds('01:02:03'), 3723.0)
        for bad in ('0', '-5', '1:60', '1:2:3:4', 'abc'):
            with self.assertRaises(ValueError):
                parse_duration_seconds(bad)

    def test_timed_duration_sends_clean_stop(self):
        with tempfile.TemporaryDirectory() as tmp, socket.socket() as listener:
            listener.bind(('127.0.0.1', 0))
            listener.listen()
            payload = b'abcde'
            stop_seen = threading.Event()

            def transmit():
                with listener.accept()[0] as c:
                    c.sendall(encode(Frame(START, HARDWARE, 1, 0, 500, 40_000_000)))
                    c.sendall(encode(Frame(DATA, HARDWARE, 1, 1, 500, 40_000_000, 4, payload)))
                    if c.recv(1) == b'S':
                        stop_seen.set()
                    c.sendall(encode(Frame(END, HARDWARE, 1, 2, 504, 40_000_000)))

            thread = threading.Thread(target=transmit)
            thread.start()
            dest = Path(tmp) / 'timed.lds'
            args = SimpleNamespace(output=dest, stop_file=None, ssh_config=None,
                                   board='root@ldendgame.local', duration='0.15')
            try:
                with patch('host.record_rf.subprocess.Popen') as popen:
                    proc = popen.return_value.__enter__.return_value
                    proc.stdout = io.BytesIO(json.dumps(dict(host='127.0.0.1', port=listener.getsockname()[1])).encode())
                    proc.wait.return_value = 0
                    res = record(args)
                    self.assertTrue(stop_seen.is_set())
                    self.assertEqual(res['samples'], 4)
                    self.assertEqual(dest.read_bytes(), payload)
            finally:
                thread.join(3)

if __name__=='__main__': unittest.main()
