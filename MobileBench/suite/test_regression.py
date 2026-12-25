import json
from pathlib import Path
import tempfile
import unittest

from .regression import ENGINES, load_reference


class RegressionTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.bank = self.root / 'dev.tsv'
        self.bank.write_text('id\tgroup\tcontext\tkeys\ttarget\n'
                             'a\t日常\t\tni\t你\nb\t日常\t\thao\t好\nc\t语境\t你\thao\t好\n')
        self.inputs = self.root / 'input.tsv'
        self.inputs.write_text('b\t\t\thao\t\na\t\t\tni\t\n')
        for engine in ENGINES:
            (self.root / (engine + '.jsonl')).write_text(''.join(
                json.dumps(dict(id=k, texts=[])) + '\n' for k in ('b', 'a')))

    def test_order_and_hashes(self):
        tasks, engines, hashes = load_reference(self.root, self.bank)
        self.assertEqual([t['id'] for t in tasks], ['b', 'a'])
        self.assertTrue(all(e['b'] == [] for e in engines.values()))
        self.bank.write_text(self.bank.read_text().replace('你', '拟'))
        self.assertNotEqual(hashes, load_reference(self.root, self.bank)[2])
        p = self.root / 'baidu.jsonl'
        p.write_text(''.join(reversed(p.read_text().splitlines(True))))
        with self.assertRaises(ValueError):
            load_reference(self.root, self.bank)

    def test_fail_closed(self):
        original = self.inputs.read_text()
        for wrong in (original.replace('ni', 'nihao'), original.replace('ni\t', 'ni\t你'),
                      original.splitlines()[0], original + original, original + 'c\t\t\thao\t\n'):
            self.inputs.write_text(wrong)
            with self.assertRaises(ValueError):
                load_reference(self.root, self.bank)
