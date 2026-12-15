from unittest.mock import patch
import hashlib
import socket
import threading
import time
from host import test_rf_stream
from host.rf_stream_buffered import receive
from host.rf_stream import HEADER, ACK, MAGIC, send
from host.rf_transfer import exact


class BufferedStreamTests(test_rf_stream.StreamTests):
    def setUp(self):
        self.patch = patch('host.test_rf_stream.receive', receive)
        self.patch.start()
        self.addCleanup(self.patch.stop)

    def test_overlap_and_two_chunk_bound(self):
        self.check_chunk_bound(2)

    def test_overlap_and_sixteen_chunk_bound(self):
        self.check_chunk_bound(16)

    def test_large_window_many_wraps_and_tail(self):
        with patch('host.test_rf_stream.receive', lambda *a: receive(*a, prefetch_chunks=16)), \
             patch('host.test_rf_stream.send', lambda *a: send(*a, window_chunks=16)):
            super().test_socket_stream_many_wraps_and_tail()

    def test_prepare_after_hash_and_before_backend(self):
        calls=[]
        def prepare(payload):
            calls.append(len(payload))
            return payload
        with patch('host.test_rf_stream.receive', lambda *a: receive(*a, prepare_payload=prepare)):
            super().test_socket_stream_many_wraps_and_tail()
        self.assertGreater(len(calls),2)

    def test_prefill_short_and_many_chunks(self):
        with patch('host.test_rf_stream.receive', lambda *a: receive(*a, prefetch_chunks=16, prefill=True)), \
             patch('host.test_rf_stream.send', lambda *a: send(*a, window_chunks=16)):
            super().test_socket_stream_many_wraps_and_tail()

    def test_invalid_window_before_io(self):
        for size in (0, 1, 17, True, 2.5):
            with self.subTest(size=size):
                with self.assertRaises(ValueError):
                    receive(None, None, 0, prefetch_chunks=size)
                with self.assertRaises(ValueError):
                    send(None, None, window_chunks=size)

    def check_chunk_bound(self, slots):
        sender, raw = socket.socketpair()
        sender.settimeout(2); raw.settimeout(2)
        received_two = threading.Event()
        payload = bytes(20)
        class CountedSocket:
            count = 0
            def recv_into(self, buffer):
                count = raw.recv_into(buffer); self.count += count
                if self.count >= slots*(HEADER.size+20): received_two.set()
                return count
            def sendall(self, data): raw.sendall(data)
            def shutdown(self, how): raw.shutdown(how)
        counted = CountedSocket()
        class SlowBackend(test_rf_stream.Backend):
            def seal(self, bank, seq, first, count, last, data):
                if seq == 0:
                    assert received_two.wait(1), 'network did not overlap first upload'
                    time.sleep(0.06)
                    assert counted.count == slots*(HEADER.size+20), 'prefetch bound exceeded'
                super().seal(bank, seq, first, count, last, data)
        backend = SlowBackend(); results=[]
        def run():
            try:results.append(receive(counted, backend, 0, 16, prefetch_chunks=slots))
            except BaseException as error:results.append(error)
        thread=threading.Thread(target=run);thread.start()
        try:
            for seq in range(slots+1):
                sender.sendall(HEADER.pack(MAGIC,seq,seq*16,16,20,seq==slots,hashlib.sha256(payload).digest())+payload)
            for seq in range(slots+1):
                self.assertEqual(ACK.unpack(exact(sender,ACK.size)),(MAGIC,seq,1))
            self.assertEqual(ACK.unpack(exact(sender,ACK.size)),(MAGIC,slots,2))
            thread.join(2)
            self.assertFalse(thread.is_alive())
            self.assertEqual(results,[dict(samples=16*(slots+1),chunks=slots+1,playback_completed=True)])
        finally:
            sender.close();raw.close();thread.join(2)
