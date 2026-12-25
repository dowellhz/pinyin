import json
import struct
import tempfile
import unittest
from pathlib import Path

from MobileBench.suite.audit import replay, delta, lexicon


class AuditTests(unittest.TestCase):
    def test_short_index_coverage(self):
        with tempfile.TemporaryDirectory() as temp:
            words = Path(temp) / 'words.bin'
            words.write_bytes(struct.pack("<4sI", b"QPY1", 0))
            self.assertEqual(lexicon(words), set())
            def encoded(s):
                return sum((ord(c)-96) << (5*i) for i, c in enumerate(reversed(s)))
            data = struct.pack("<4sIII", b"QPS1", 5, 2, 2)
            for s, slot in [('ju', 2), ('ku', 1), ('shi', 1), ('shu', 2), ('jian', 1),
                            ('sj', 0), ('sjk', 1)]:
                data += struct.pack("<II", encoded(s), slot)
            data += struct.pack("<I8s", (197 << 24) | (210 << 16) | 65, '时间'.encode("utf-16-le"))
            data += struct.pack("<I8s", (151 << 24) | 4096 | 128 | 2, '数据库'.encode("utf-16-le"))
            index = words.with_name("short.qps")
            index.write_bytes(data)
            matches = lexicon(words, {"数据库"})
            self.assertEqual(len(matches), 8)
            self.assertIn(("sjuk", "数据库"), matches)
            self.assertNotIn(("shjuk", "数据库"), matches)
            self.assertIn(("shijian", "时间"), lexicon(words))
            for invalid in (data[:-1], data[:9], b"QPS2" + data[4:]):
                index.write_bytes(invalid)
                with self.assertRaises(ValueError):
                    lexicon(words)

    def setUp(self):
        self.tasks = [dict(id='E001', group='pair', keys='bianyi', target='编译'),
                      dict(id='E002', group='pair', keys='bianyi', target='变异')]

    def test_keep_pairs_and_index_coverage(self):
        stats = delta(self.tasks, [1, 0], [2, 1], {('bianyi','变异')})
        self.assertEqual(stats['ci'], [0, 0])
        self.assertEqual(stats['new_exact_index'], 1)
        self.assertEqual((stats['gains'], stats['losses']), (1, 1))

    def test_reject_mixed_modes_and_duplicate_observations(self):
        with tempfile.TemporaryDirectory() as temp:
            file = Path(temp) / 'run.jsonl'
            rows = [dict(id=t['id'], measurement='settled', candidates=[
                dict(text=t['target'], consumed=i+5)]) for i,t in enumerate(self.tasks)]
            def save():
                file.write_text('\n'.join(map(json.dumps, rows)))
            save()
            self.assertEqual(replay(file, self.tasks, True), [0, 1])
            with self.assertRaises(ValueError):
                replay(file, self.tasks)
            rows[0]['id'] = rows[1]['id']
            save()
            with self.assertRaises(ValueError):
                replay(file, self.tasks, True)
