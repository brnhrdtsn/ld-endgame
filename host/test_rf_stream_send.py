import io
import json
from pathlib import Path
import socket
import tempfile
import threading
import unittest
from unittest.mock import patch

from host import rf_stream_send as sender


class RfStreamSendTests(unittest.TestCase):
    def test_parse_time_samples_and_full_lds_extent(self):
        self.assertEqual(sender.parse_time_samples('1'), 40_000_000)
        self.assertEqual(sender.parse_time_samples('00:01:30'), 90 * 40_000_000)
        for bad in ('-1', '1:60', 'abc', '0.0000001'):
            with self.assertRaises(ValueError):
                sender.parse_time_samples(bad)

        with tempfile.TemporaryDirectory() as tmp:
            # 100 samples = 125 bytes (100 % 16 == 4 -> aligns down to 96 samples)
            lds = Path(tmp) / 'clip.lds'
            lds.write_bytes(bytes(125))
            start, count = sender.resolve_extent(lds, False)
            self.assertEqual((start, count), (0, 96))

            start2, count2 = sender.resolve_extent(lds, False, source_first=32)
            self.assertEqual((start2, count2), (32, 64))

            start3, count3 = sender.resolve_extent(lds, False, samples=48, first=16)
            self.assertEqual((start3, count3), (16, 48))

    def test_probe_flac_duration_ts_and_extent(self):
        fake_probe = json.dumps({
            'streams': [{
                'codec_name': 'flac',
                'sample_rate': '40000',
                'channels': 1,
                'bits_per_raw_sample': '16',
                'duration_ts': 160_000_004,
            }]
        })
        with patch('host.rf_stream_send.subprocess.run') as run_mock:
            run_mock.return_value.stdout = fake_probe
            start, count = sender.resolve_extent(
                Path('dummy.ldf'), True, start='1', ffprobe='ffprobe',
            )
            # 160_000_004 - 40_000_000 = 120_000_004 -> aligned down to 16 = 120_000_000
            self.assertEqual((start, count), (40_000_000, 120_000_000))

    def test_build_ssh_command_optional_config(self):
        cmd1 = sender.build_ssh_command('root@ldendgame.local', 40_000_000)
        self.assertNotIn('-F', cmd1)
        self.assertIn('root@ldendgame.local', cmd1)
        self.assertTrue(cmd1[-1].endswith(' 40000000 0'))
        self.assertNotIn('\n', cmd1[-1])

        cmd2 = sender.build_ssh_command('ld-endgame', 80_000_000, ssh_config=Path('de25.conf'), remote_trace=True)
        self.assertEqual(cmd2[:3], ['ssh', '-F', 'de25.conf'])
        self.assertTrue(cmd2[-1].endswith(' 80000000 1'))

    def test_turnkey_board_mode_handshake_and_send(self):
        with tempfile.TemporaryDirectory() as tmp, socket.socket() as listener:
            listener.bind(('127.0.0.1', 0))
            listener.listen(1)
            port = listener.getsockname()[1]
            lds = Path(tmp) / 'test.lds'
            lds.write_bytes(bytes(80))  # 64 samples

            accepted = threading.Event()
            def accept_one():
                with listener.accept()[0]:
                    accepted.set()

            t = threading.Thread(target=accept_one, daemon=True)
            t.start()

            class FakeProc:
                def __init__(self):
                    self.stdin = io.StringIO()
                    self.stdout = io.StringIO(
                        json.dumps({'host': '127.0.0.1', 'port': port, 'session': 42}) + '\n'
                        + json.dumps({'status': 'PASS', 'session': 42}) + '\n'
                    )
                    self.stderr = io.StringIO('')
                    self._rc = 0
                def poll(self): return self._rc
                def wait(self, timeout=None): return self._rc
                def terminate(self): self._rc = -15
                def kill(self): self._rc = -9

            out_buf = io.StringIO()
            with patch('host.rf_stream_send.subprocess.Popen', return_value=FakeProc()), \
                 patch('host.rf_stream_send.send', return_value={'samples': 64}) as send_mock, \
                 patch('sys.stdout', out_buf):
                sender.main([str(lds), '--board', 'root@ldendgame.local'])
            t.join(3)
            self.assertTrue(accepted.is_set())
            self.assertEqual(send_mock.call_args.args[3], 64)
            res = json.loads(out_buf.getvalue())
            self.assertEqual(res['session'], 42)
            self.assertEqual(res['board_status'], 'PASS')
            self.assertEqual(res['source_format'], 'lds')


if __name__ == '__main__':
    unittest.main()
