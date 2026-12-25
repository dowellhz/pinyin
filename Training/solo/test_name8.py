"""Regression tests for real unconditioned model scores and the cold-input cache."""
from copy import deepcopy
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import torch

from . import name8
from .training import load_model, vocabulary


class NameReadingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        torch.set_num_threads(2)
        cls.ids = vocabulary(name8.VOCAB)
        cls.model = load_model(name8.FP32, name8.VOCAB).eval()
        cls.cases = name8.groups(cls.ids)
        cls.cache = json.loads(name8.CACHE.read_text())

    def test_no_label_or_candidate_order_leak(self):
        changed = {key: ("", list(reversed(words)), next(w for w in words if w != label))
                   for key, (_, words, label) in self.cases.items()}
        expected = name8.score_cache(self.model, self.cases, self.ids, self.cache["graph"])
        self.assertEqual(expected, name8.score_cache(self.model, changed, self.ids, self.cache["graph"]))
        self.assertEqual(len(self.cases), 3)
        for key, (context, words, label) in self.cases.items():
            self.assertEqual(context, "")
            self.assertEqual(len(words), 12)
            scores = expected["readings"][key]
            self.assertEqual(max(scores, key=scores.get), label)

    def test_reject_mismatched_cache(self):
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / "scores.json"
            for field in ("model", "value"):
                cache = deepcopy(self.cache)
                if field == "model":
                    cache["graph"] = "0" * 64
                else:
                    scores = next(iter(cache["readings"].values()))
                    scores[next(iter(scores))] += .5
                path.write_text(json.dumps(cache))
                with self.assertRaises(ValueError):
                    name8.verify(cache=path)

    def test_reject_incomplete_input(self):
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / "data.tsv"
            for invalid in ("", "123\t同音\t同音\t童音", "tongyin\t同音\t同音\t同音",
                            "tongyin\t同音\t童音\t童因"):
                path.write_text(invalid)
                with self.assertRaises(ValueError):
                    name8.groups(self.ids, path)
