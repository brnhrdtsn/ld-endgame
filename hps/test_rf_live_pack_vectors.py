"""Run beside rf_live_pack.so to check wire order, record tails and validation."""
from pathlib import Path
import random
import struct
import unittest
import zlib

from rf_block_encoder import PackedStream


class Samples(PackedStream):
    def frame(self, kind, payload=b""):
        return payload


def record(sequence, start, samples, padding=0):
    kind = 1 if samples else 2
    head = struct.pack("<6Q", 0x4c44524600010000 | kind, 1, sequence, start, len(samples), 0)
    words = samples + [padding] * (-len(samples) % 4)
    body = head + struct.pack(f"<{len(words)}H", *words)
    return body + struct.pack("<Q", zlib.crc32(body))


@unittest.skipUnless(Path(__file__).with_name("rf_live_pack.so").is_file(), "requires native packer")
class PackTest(unittest.TestCase):
    def setUp(self):
        self.packer = Samples()
        self.packer.start(1, 0)

    def test_vectors(self):
        rng = random.Random(995)
        samples = []
        raw = bytearray()
        lengths = [512, 32, 33, 1, 31, 64, 63, 511, 4, 5, 7, 9]
        for seq, n in enumerate(lengths):
            group = [rng.randrange(1024) for _ in range(n)]
            raw.extend(record(seq, len(samples), group))
            samples.extend(group)
        self.assertEqual(len(samples) % 4, 0)
        raw.extend(record(len(lengths), len(samples), []))
        expected = bytearray()
        for i in range(0, len(samples), 4):
            a, b, c, d = samples[i:i+4]
            expected.extend((a << 30 | b << 20 | c << 10 | d).to_bytes(5, "big"))
        for stride in (1, 53, 1080, 4096):
            with self.subTest(stride=stride):
                packer = Samples()
                packer.start(1, 0)
                data = memoryview(raw)
                result = b"".join(packer.feed(data[i:i+stride]) for i in range(0, len(raw), stride))
                self.assertEqual(result, expected)
                self.assertEqual(packer.state.ended, 1)

    def test_rejects_codes(self):
        for index in (*range(32), 507, 511):
            with self.subTest(index=index):
                words = [0] * 512
                words[index] = 1024
                with self.assertRaisesRegex(ValueError, r"\(-6\)"):
                    self.packer.feed(record(0, 0, words))

    def test_rejects_nonzero_padding_and_corrupt_crc(self):
        with self.assertRaisesRegex(ValueError, r"\(-6\)"):
            self.packer.feed(record(0, 0, [0] * 33, padding=1))
        damaged = bytearray(record(0, 0, [1] * 64))
        damaged[55] ^= 2
        with self.assertRaisesRegex(ValueError, r"\(-3\)"):
            self.packer.feed(damaged)


if __name__ == "__main__":
    unittest.main()
