import hashlib
from pathlib import Path
import socket
import tempfile
import threading
import unittest

from host.rf_stream import ACK, HEADER, MAGIC, send, receive


class Backend:
    """Functional boundary model, not a physical FPGA backend."""
    def __init__(self):
        self.records = []
        self.aborted = False
        self.finished = False
    def acquire(self, seq, first, count, last):
        return seq % 2
    def seal(self, bank, seq, first, count, last, payload):
        assert bank == seq % 2
        self.records.append((first, count, last, bytes(payload)))
    def finish(self):
        self.finished = True
    def abort(self):
        self.aborted = True


class StreamTests(unittest.TestCase):
    def test_socket_stream_many_wraps_and_tail(self):
        data = bytes(range(256))*105
        data = data[:len(data)//20*20]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)/'test.lds'
            path.write_bytes(data)
            sender, receiver = socket.socketpair()
            sender.settimeout(3); receiver.settimeout(3)
            backend = Backend(); results=[]
            def work():
                try: results.append(receive(receiver, backend, 16, 64))
                except BaseException as error: results.append(error)
            worker=threading.Thread(target=work)
            worker.start()
            try:
                result=send(sender,path,16,len(data)//5*4-16,64)
                worker.join(4)
                self.assertFalse(worker.is_alive())
                self.assertEqual(results,[result])
                self.assertGreater(result['chunks'],100)
                self.assertEqual(b''.join(r[3] for r in backend.records),data[20:])
                self.assertTrue(backend.finished)
                self.assertFalse(backend.aborted)
                self.assertTrue(backend.records[-1][2])
            finally:
                sender.close();receiver.close();worker.join(4)

    def test_bad_descriptor_checksum_and_disconnect_abort(self):
        data=b'\0'*20
        correct=(MAGIC,0,0,16,20,1,hashlib.sha256(data).digest())
        packets=[]
        for index,value in [(0,b'INVALID!'),(1,1),(2,16),(3,32),(4,1000000000),(5,2),(6,b'\0'*32)]:
            fields=list(correct);fields[index]=value
            packets.append(HEADER.pack(*fields)+data)
        packets += [HEADER.pack(*correct)+data[:10],HEADER.pack(*correct)[:10]]
        for packet in packets:
            with self.subTest(packet=packet[:20]):
                sender,receiver=socket.socketpair();receiver.settimeout(1)
                backend=Backend()
                try:
                    sender.sendall(packet);sender.shutdown(socket.SHUT_WR)
                    with self.assertRaises((ValueError, OSError)):
                        receive(receiver,backend,0,64)
                    self.assertTrue(backend.aborted)
                    self.assertFalse(backend.finished)
                    self.assertEqual(backend.records,[])
                finally:sender.close();receiver.close()

    def test_backend_failure_never_acknowledges_completion(self):
        class Fault(Backend):
            def finish(self): raise RuntimeError('underrun')
        sender,receiver=socket.socketpair();sender.settimeout(1)
        data=b'\0'*20
        try:
            sender.sendall(HEADER.pack(MAGIC,0,0,16,20,1,hashlib.sha256(data).digest())+data)
            backend=Fault()
            with self.assertRaises(RuntimeError):receive(receiver,backend,0,64)
            self.assertTrue(backend.aborted)
            self.assertEqual(ACK.unpack(sender.recv(ACK.size)),(MAGIC,0,1))
            receiver.close()
            self.assertEqual(sender.recv(ACK.size),b'')
        finally:sender.close();receiver.close()

if __name__=='__main__':unittest.main()
