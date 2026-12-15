"""Wire-level checks on Linux with ethadc_packets.so built beside rf_ethadc.py."""
import platform
import socket
import struct
import sys
import unittest
from pathlib import Path

from rf_ethadc import EthadcSender, QueuedSender


@unittest.skipUnless(sys.platform.startswith("linux") and
                     Path(__file__).with_name("ethadc_packets.so").exists(),
                     "requires the Linux ethadc packetizer")
class EthadcWireTest(unittest.TestCase):
    def exercise(self, size, first=0, queued=False, jumbo=False):
        source = bytes(i % 251 for i in range(size))
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as receiver:
            receiver.bind(("127.0.0.1", 0))
            receiver.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 20)
            receiver.settimeout(1)
            sender = EthadcSender(*receiver.getsockname(), use_sendmmsg=queued, jumbo=jumbo)
            self.addCleanup(sender.close)
            sender.packets = first
            transport = QueuedSender(sender, None) if queued else sender
            if queued:
                self.addCleanup(transport.close)
            # The first write ends in the middle of a packed sample group.
            transport.sendall(source[:417])
            transport.sendall(source[417:])
            transport.finish()
            result = bytearray()
            seq = first
            while len(result) < size:
                packet = receiver.recv(9000)
                length = min(8950 if jumbo else 1440, size - len(result))
                last = len(result) + length == size
                self.assertEqual(struct.unpack_from("<HBBIIHH", packet),
                                 (0xe7ad, 1, 4, seq & 0xffffffff, 40000000,
                                  length, int(seq == 0) | (2 if last else 0)))
                self.assertEqual(len(packet), 16 + length)
                result.extend(packet[16:])
                seq += 1
            self.assertEqual(source, result)
            self.assertEqual(sender.packets, seq)

    @unittest.skipIf("microsoft" in platform.release().lower() and platform.release().startswith("4."),
                     "WSL1 4.4 kernel silently ignores UDP_SEGMENT cmsg")
    def test_lengths(self):
        for size in (5, 1440, 1445, 1440 * 34):
            with self.subTest(size=size):
                self.exercise(size)

    @unittest.skipIf("microsoft" in platform.release().lower() and platform.release().startswith("4."),
                     "WSL1 4.4 kernel silently ignores UDP_SEGMENT cmsg")
    def test_sequence_wrap(self):
        self.exercise(2885, 0xffffffff)

    def test_queued_wire(self):
        self.exercise(1440 * 34, 0xffffffff, queued=True)

    def test_jumbo_wire(self):
        self.exercise(8950 * 3 + 5, 0xffffffff, queued=True, jumbo=True)


class QueueTest(unittest.TestCase):
    def test_send_failure_reaches_caller(self):
        class Sink:
            def sendall(self, data):
                raise OSError("injected send failure")

            def finish(self):
                raise AssertionError("END after a failed send")

        worker = QueuedSender(Sink(), None)
        self.addCleanup(worker.close)
        worker.sendall(b"data")
        with self.assertRaisesRegex(OSError, "injected send failure"):
            worker.finish()

    def test_abort_without_end(self):
        class Sink:
            def finish(self):
                raise AssertionError("END after abort")

        worker = QueuedSender(Sink(), None)
        worker.close()
        self.assertIsNone(worker.error)


if __name__ == "__main__":
    unittest.main()
