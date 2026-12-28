"""Holdout isolation and drift checks, without fetching the public corpora."""
import hashlib
from collections import Counter
import json
from pathlib import Path
import random
import tempfile
import unittest
from unittest.mock import patch

from . import short_eval as se


class ShortEvalTests(unittest.TestCase):
    def test_usage_positions(self):
        path = Path(se.__file__).with_name("usage_positions.tsv")
        self.assertEqual(se.digest(path), se.USAGE)
        rows = [line.split("\t") for line in path.read_text().splitlines()]
        self.assertEqual(len(rows), 3600)
        self.assertEqual(len({r[0] for r in rows}), len(rows))
        counts = Counter()
        for doc, offset, length, group in rows:
            index = int(doc[1:])
            if doc.startswith("d"):
                self.assertTrue(6_400_000 <= index < 6_560_000)
            else:
                self.assertEqual(doc[0], "w")
                self.assertTrue(0 <= index < 40_000)
            self.assertTrue(int(offset) >= 0 and 4 <= int(length) <= 12)
            counts[doc[0], group] += 1
        self.assertEqual(counts, {(s, t): 600 for s in "dw" for t in ("dou", "du", "net")})

    def test_only_drop_the_adverb_vowel(self):
        sounds = ["du", "zhe", "du", "xi", "huan"]
        self.assertEqual(list(se.usage_keys("读者都喜欢", sounds, "dou")),
                         [("dou", "duzhedouxihuan"), ("omit", "duzheduxihuan")])
        self.assertEqual(list(se.usage_keys("都市生活", ["du", "shi", "sheng", "huo"], "du")),
                         [("du", "dushishenghuo")])
        with self.assertRaises(ValueError):
            list(se.usage_keys("大家好", ["da", "jia", "hao"], "dou"))

    def test_pair_positions(self):
        self.check_positions("short_pairs.tsv", se.PAIRS, (10, 11, 12), 50_000)
        self.check_positions("short_confirm.tsv", se.CONFIRM, (2, 5, 6, 8), 18_000)

    def check_positions(self, filename, expected_digest, residues, web_count):
        path = Path(se.__file__).with_name(filename)
        self.assertEqual(se.digest(path), expected_digest)
        rows = [s.split("\t") for s in path.read_text().splitlines()]
        self.assertEqual(len(rows), 6800)
        self.assertEqual(len({s for s, _ in rows}), 6800)
        for batch, expected in ((rows[:5000], dict(chat=2000, phrase=1000, web=2000)),
                                (rows[5000:], dict(chat=900, web=900))):
            counts = Counter()
            for source, start in batch:
                i = int(source[1:])
                if source[0] == "d":
                    self.assertTrue(6_640_000 <= i < 6_818_000 and i % 13 in residues)
                    counts["chat" if i % 2 else "phrase"] += 1
                else:
                    self.assertTrue(source[0] == "w" and 0 <= i < web_count)
                    counts["web"] += 1
                self.assertGreaterEqual(int(start), 0)
            self.assertEqual(counts, expected)

    def test_perturbations(self):
        self.assertFalse(list(se.edits(["a", "o"], "doc")))
        for sounds in (["shi", "jie"], ["pin", "yin"], ["shu", "ju"]):
            values = list(se.edits(sounds, "stable"))
            self.assertEqual(values, list(se.edits(sounds, "stable")))
            self.assertEqual(len(values), 2)
            self.assertIn(values[0][0], ("neighbor", "duplicate", "swap", "omit"))
            self.assertIn(values[1][0], ("retroflex", "nasal"))
            self.assertTrue(all(key != "".join(sounds) for _, key in values))

    def test_spelling_choices(self):
        rng = random.Random(311)
        self.assertIsNone(se.spellings(["a", "o"], rng))
        full, initials, mixed = se.spellings(["shu", "ju", "ku"], rng)
        self.assertEqual((full, initials), ("shujuku", "sjk"))
        self.assertIn(mixed, {"shujk", "sjuk", "sjku", "shujuk", "shujku", "sjuku"})

    def test_fixed_positions(self):
        path = Path(se.__file__).with_name("short_positions.tsv")
        self.assertEqual(se.digest(path), se.POSITIONS)
        rows = [s.split("\t") for s in path.read_text().splitlines()]
        self.assertEqual(len(rows), 1050)
        self.assertEqual(len(set(r[0] for r in rows)), 1050)
        for unit, offset, mask in rows:
            kind, index = unit.split("/")
            self.assertIn(kind, {"ud", "chat", "clause"})
            if kind != "ud":
                self.assertEqual(int(index) % 13, 7)
                self.assertTrue(6_640_000 <= int(index) < 6_818_000)
            self.assertTrue(int(offset) >= 0 and 1 <= int(mask) < 15)

    def test_fresh_sources_and_spelling_masks(self):
        path = Path(se.__file__).with_name("short_fresh.tsv")
        self.assertEqual(se.digest(path), se.FRESH)
        rows = [line.split("\t") for line in path.read_text().splitlines()]
        self.assertEqual(len(rows), 4800)
        self.assertEqual(len({r[0] for r in rows}), len(rows))
        for batch, size in ((rows[:1800], 600), (rows[1800:], 1000)):
            kinds = Counter()
            for source, start, length, mask in batch:
                index = int(source[1:])
                if source.startswith("d"):
                    self.assertTrue(6_640_000 <= index < 6_818_000 and index % 13 == 9)
                    kinds["chat" if index % 2 else "phrase"] += 1
                else:
                    self.assertTrue(source.startswith("w") and index >= 0)
                    kinds["web"] += 1
                self.assertTrue(int(start) >= 0 and 2 <= int(length) <= 4)
                self.assertTrue(0 < int(mask) < (1 << int(length)) - 1)
            self.assertEqual(kinds, dict(web=size, chat=size, phrase=size))

    def test_blind_files_and_drift(self):
        task = dict(id="1", keys="shuju", style="full", unit="doc", target="数据")
        blind = "1\t\t\tshuju\t\n"
        labels = json.dumps(task, ensure_ascii=False) + "\n"
        def checksums(text):
            return dict.fromkeys(("dev", "test"), hashlib.sha256(text.encode()).hexdigest())
        with tempfile.TemporaryDirectory() as temp, patch.dict(se.INPUTS, checksums(blind)), \
                patch.dict(se.LABELS, checksums(labels)):
            folder = Path(temp)
            with self.assertRaisesRegex(ValueError, "Overlapping"):
                se.write_splits(folder, {"dev": [task], "test": [task]})
            with self.assertRaisesRegex(ValueError, "drift"):
                se.write_splits(folder, {"test": [dict(task, target="书局")]})
            self.assertFalse(list(folder.iterdir()))
            se.write_splits(folder, {"test": [task]})
            self.assertEqual((folder / "test.tsv").read_text(), blind)
            with self.assertRaises(FileExistsError):
                se.write_splits(folder, {"test": [task]})
