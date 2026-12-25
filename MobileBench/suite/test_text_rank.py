import json
from pathlib import Path
import tempfile
import unittest
from .neutral import latin, candidates
from .text_rank import compare, rank, read_outputs


class CandidateTests(unittest.TestCase):
    def test_normalization(self):
        self.assertEqual(latin("nǚ'ér"), "nver")
        self.assertEqual(rank("é", ["e\u0301"]), 1)
        self.assertEqual(rank("目标", ["目"] * 8 + ["目标"]), 0)
        text = "1\t今天\t_\tNOUN\t_\t_\t_\t_\t_\tTranslit=jīntiān\n"
        self.assertEqual(list(candidates(text)), [(0, "今天", "jintian")])

    def test_matching(self):
        ts = [dict(id="a", target="甲", group="单字"), dict(id="b", target="乙", group="单字")]
        result = compare(ts, {"test": {"b": [], "a": ["家", "甲"]}})["test"]
        self.assertEqual((result["top1"], result["top3"], result["empty"]), (0, 1, 1))
        with self.assertRaises(ValueError):
            compare(ts, {"test": {"a": ["甲"]}})
        with self.assertRaises(ValueError):
            compare([dict(ts[0], context="前文")], {"test": {"a": ["甲"]}})

    def test_compatible_logs(self):
        rows = [{"id":"a","texts":["你"]},{"id":"b","candidates":[{"text":"好","consumed":3}]}]
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)/"output.jsonl"
            p.write_text("\n".join(map(json.dumps, rows)))
            self.assertEqual(read_outputs([p]), {"a":["你"], "b":["好"]})
            with self.assertRaises(ValueError):
                read_outputs([p, p])
