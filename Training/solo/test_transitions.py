"""Check QPL1 boundaries and data provenance without a local training corpus."""
import struct
import unittest

import numpy as np

from . import transitions as table


class TransitionTests(unittest.TestCase):
    def test_count(self):
        counts = np.zeros((7, 7), dtype="<u4")
        stream = np.array([2, 4, 5, 3, 2, 6, 5, 3], dtype="<u2")
        table.accumulate(counts, stream, 3, chunk=2)
        self.assertEqual(counts.sum(), 21)
        self.assertEqual(counts[5, 6], 0)
        self.assertEqual(counts[5, 3], 6)
        self.assertEqual(counts[2, 6], 3)
        for invalid in ([], [2, 3, 4], [2, 7, 3], [4, 3]):
            with self.assertRaises(ValueError):
                table.accumulate(counts, np.array(invalid, dtype="<u2"), 1)

    def test_pack(self):
        # Vocabulary IDs deliberately differ from Unicode order.
        tokens = ["<pad>", "<unk>", "<bos>", "<eos>", "三", "丁", "一"]
        counts = np.zeros((7, 7), dtype="<u4")
        counts[4, 4:] = [499, 500, 1000]
        data = table.pack(counts, tokens)
        self.assertEqual(struct.unpack_from("<4sI", data), (b"QPL1", 2))
        row = ord("三") - table.HAN
        self.assertEqual(struct.unpack_from("<II", data, 8 + 4 * row), (0, 2))
        first, low, second, high = struct.unpack("<HBHB", data[-6:])
        self.assertEqual((first, second), (0, 1))
        self.assertLess(low, high)
        self.assertEqual(len(data), 12 + 6 * table.COUNT + 6)
        with self.assertRaises(ValueError):
            table.pack(counts, tokens[:-1] + ["三"])

    def test_bundled(self):
        self.assertEqual(len(table.schedule()), 75)
        data = (table.ROOT / "Resources/pairs.qpl").read_bytes()
        magic, count = struct.unpack_from("<4sI", data)
        self.assertEqual((magic, count), (b"QPL1", 288992))
        rows = np.frombuffer(data, offset=8, count=table.COUNT + 1, dtype="<u4")
        self.assertEqual((rows[0], rows[-1]), (0, count))
        self.assertTrue((rows[:-1] <= rows[1:]).all())
        edges = np.frombuffer(data, offset=12 + 6 * table.COUNT,
                              dtype=[("dest", "<u2"), ("cost", "u1")])
        self.assertEqual(len(edges), count)
        self.assertLess(edges["dest"].max(), table.COUNT)
        for start, end in zip(rows[:-1], rows[1:], strict=True):
            dest = edges["dest"][start:end]
            self.assertTrue((dest[:-1] < dest[1:]).all())
