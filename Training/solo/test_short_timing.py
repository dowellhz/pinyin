"""The driver must distinguish queue contention from a wrong model prediction."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from . import short_timing as st


def task(i):
    return dict(id=str(i), context="", keys="sjuk", target="数据库")


def example(index, page, final="1,0,0", attempts="2\t0\t0", times="0 0.1 0.2 0.3"):
    return f"{index},{final}\t{attempts}\t{times}\t{json.dumps(page)}"


class TimingTests(unittest.TestCase):
    def test_scoring_and_waits(self):
        a = st.parse(example(0, ["", "数据库"], "1,1,0", "3\t1\t1"), 0, task(0))
        b = st.parse(example(1, ["数据库"], "0,0,0", "1\t0\t1"), 1, task(1))
        self.assertEqual((a[0], b[0]), (2, 1))
        report = st.summarize([a, b], [1, 0], [11, 13])
        self.assertEqual(report["finals"], [1, 1, 0])
        self.assertEqual(report["attempts"], [4, 1, 2])
        self.assertEqual((report["keys"], report["end_mib"]), (8, 12))
        self.assertEqual((report["top1"], report["top8"]), (1, 2))
        self.assertEqual((report["lost"], report["gained"]), (1, 1))

    def test_bad_rows(self):
        for line in (example(1, []), example(0, ["字"]*9), example(0, [None]),
                     example(0, [], times="1 2 3"), example(0, [], times="1 nan 3 4"),
                     example(0, [], "1,1,0", "2\t0\t1"),
                     example(0, [], "1,1,1", "3\t1\t1"),
                     example(0, [], "0,0,0", "4\t1\t1")):
            with self.subTest(line=line), self.assertRaises(ValueError):
                st.parse(line, 0, task(0))

    def test_rotation_is_blind_and_verified(self):
        def fake(cmd, input, **kwargs):
            seen.append(cmd[0].name)
            self.assertEqual(cmd[2], "--last-wait")
            self.assertEqual(input, "\tsjuk\n")
            return subprocess.CompletedProcess(cmd, 0, example(0, ["数据库"]), '{"rows":1,"end":14}')
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            data = root/"Resources"
            (data/"Smart").mkdir(parents=True)
            for rel in ("words.bin", "Smart/lm.qpc", "Smart/vocab.json"):
                (data/rel).write_bytes(b"test")
            labels = root/"labels"
            labels.write_text("".join(json.dumps(task(i))+"\n" for i in range(6)))
            ref = root/"settled"
            ref.write_text("".join(json.dumps(dict(id=str(i), candidates=[], measurement="settled"))+"\n"
                                   for i in range(6)))
            builds = [(n, root/n, root, ref) for n in "abc"]
            for _, exe, _, _ in builds:
                exe.touch()
            with self.assertRaisesRegex(ValueError, "frozen"):
                st.measure(labels, builds)
            seen = []
            with patch.dict(st.LABELS, test=st.digest(labels)), patch.object(st, "BLOCK", 1), \
                    patch.object(subprocess, "run", side_effect=fake):
                result = st.measure(labels, builds)
                self.assertEqual("".join(seen), "abcacbbacbcacabcba")
                self.assertEqual(result["results"]["a"]["gained"], 6)
                self.assertNotIn("sjuk", str(result))
                self.assertNotIn("数据库", str(result))
                with self.assertRaisesRegex(ValueError, "distinct"):
                    st.measure(labels, builds*2)
                ref.write_text(ref.read_text().splitlines()[0]+"\n")
                with self.assertRaisesRegex(ValueError, "Wrong IDs"):
                    st.measure(labels, builds)


if __name__ == "__main__":
    unittest.main()
