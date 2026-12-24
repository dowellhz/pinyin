import json
import tempfile
import unittest
from pathlib import Path

from MobileBench.suite.audit import replay, delta


class AuditTests(unittest.TestCase):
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
