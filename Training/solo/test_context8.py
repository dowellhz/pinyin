"""Offline regressions for the 8M comparison, selection and data filters."""
from __future__ import annotations

from collections import Counter
import json
from pathlib import Path
import random
import tempfile
import unittest

import numpy as np

from . import boundary_data, boundary_fit, cached8, compare8, confusions, import_context, live8, long8, paired8
from .pack_rank import CTX, START, WIDTH, record


class BoundaryTests(unittest.TestCase):
    def test_long_context_is_one_message(self):
        short = "今天的天气晴朗，适合出去散步"
        two = json.dumps([short, short])
        self.assertEqual(list(long8.samples(two, "chat", random.Random(1))), [])
        sentence = "清晨沿着河边的小路散步，许多小鸟还在远处树梢上轻声歌唱。"
        original = json.dumps([sentence * 5])
        records = list(long8.samples(original, "chat", random.Random(1)))
        self.assertGreater(len(records), 0)
        for left, right in records:
            self.assertIn(left+right, sentence * 5)
            self.assertTrue(21 <= len(left) <= 64)
            self.assertTrue(2 <= len(right) <= 6)
            self.assertRegex(right, r"^[一-鿿]+$")

    def test_extract(self):
        values = list(boundary_data.edges("春天到了，花儿开了!今天天气很好。"))
        self.assertEqual(values, [("春天到了", "，", "花儿开了"), ("花儿开了", "！", "今天天气很好")])
        self.assertEqual(list(boundary_data.edges("上午， QP。晚上")), [])
        self.assertEqual(list(boundary_data.edges("上午？！晚上")), [("上午", "！", "晚上")])
        self.assertEqual(list(boundary_data.edges("春"*30+"；"+"冬"*40)), [("春"*20,"；","冬"*24)])

    def test_invalid_boundaries(self):
        ok = np.zeros((2, 32), "<u2")
        ok[0, :6] = [2, 9, 8, 1, 7, 4]
        ok[1, :8] = [2, 5, 6, 8, 1, 10, 5, 12]
        self.assertEqual(boundary_fit.validate(ok), (5, 5))
        for i, j, x in ((0, 2, 1), (1, 4, 4), (0, 0, 3), (0, 5, 0), (1, 2, 0),
                        (0, 4, 12288), (0, 2, 3), (0, 30, 8)):
            bad = ok.copy()
            bad[i, j] = x
            with self.subTest(i=i, j=j, x=x), self.assertRaises(ValueError):
                boundary_fit.validate(bad)
        with self.assertRaises(ValueError):
            boundary_fit.validate(ok.astype(int))
        with self.assertRaises(ValueError):
            boundary_fit.validate(ok[:, :31])

    def test_homophone_spans(self):
        rng = random.Random(187)
        lex = {"工人": ("工人", "公认"), "工": ("工", "功"), "人": ("人", "仁")}
        text = "支持工人权益"
        pairs = [confusions.compete(text, lex, rng) for _ in range(100)]
        items = [r for r in pairs if r is not None]
        self.assertGreater(len(items), 30)
        for context, gold, pool, size, rest in items:
            self.assertTrue(text.startswith(context+gold))
            self.assertEqual(len(pool), 2)
            self.assertIn(gold, pool)
            rival = next(s for s in pool if s != gold)
            self.assertEqual(len(rival), len(gold))
            self.assertEqual(rival[:len(gold)-rest-size], gold[:len(gold)-rest-size])
            self.assertEqual(rival[len(gold)-rest:], gold[len(gold)-rest:])

    def test_ranking_input(self):
        ids = {"到": 4, "早": 5, "找": 6}
        table = np.array([record("到", ["早","找"], 0, ids)], "<i2")
        import_context.validate(table)
        for offset, value in ((0, 2), (4, 2), (START, 1), (START+1, 1),
                              (START+CTX, 2), (START+CTX+WIDTH+1, 4)):
            bad = table.copy()
            bad[0, offset] = value
            with self.assertRaises(ValueError):
                import_context.validate(bad)


class CachedTests(unittest.TestCase):
    @staticmethod
    def state(length):
        v = np.empty((6,4,length,64), np.float32)
        return v, v, np.empty((length,256), np.float32), np.zeros(length, np.float32)

    def test_separate_calls_and_visibility(self):
        left = cached8.context_feed([2, 5, 7])
        np.testing.assert_array_equal(left["visible"], np.tri(3, dtype=bool))
        with self.assertRaises(ValueError):
            cached8.context_feed([3])
        shared = {}
        feed = cached8.page_feed(3, self.state(3), shared, [[6, 7], [10, 7], [6]])
        self.assertEqual(feed["nodes"].tolist(), [6, 10])
        self.assertEqual(feed["positions"].tolist(), [3, 3])
        self.assertEqual(feed["steps"].tolist(), [[2,3],[2,4],[2,0]])
        self.assertEqual(feed["visible"][:, 3:].tolist(), [[True,False],[False,True]])
        more = cached8.page_feed(3, self.state(5), shared, [[6,7,8], [6,7,9], [10,7,8]])
        self.assertEqual(more["nodes"].tolist(), [7,7])
        self.assertEqual(more["steps"].tolist(), [[2,3,5], [2,3,5], [2,4,6]])
        self.assertEqual(more["visible"][:,3:].tolist(),
                         [[True,False,True,False], [False,True,False,True]])
        last = cached8.page_feed(3, self.state(7), shared, [[10,7,8]])
        self.assertEqual(last["visible"].shape, (0,7))
        self.assertEqual(last["steps"].tolist(), [[2,4,6]])
        with self.assertRaises(ValueError):
            cached8.page_feed(3, self.state(3), shared, [[10]])


class ComparisonTests(unittest.TestCase):
    def setUp(self):
        self.rows = [
            dict(context="", choices=["假","家"], target="家", group="jia"),
            dict(context="上下", choices=["是","时"], target="是", group="shi"),
            dict(context="上下", choices=["事","市"], target="时", group="shi"),
            dict(context="", choices=["点"], target="点", group="dian"),
            dict(context="", choices=[], target="空", group="kong"),
        ]
        for r in self.rows:
            r.update(source="chat", seen=False, style="full", level="suffix" if r["context"] else "full")
        self.names = ["ref", "new"]
        self.scores = np.full((5, 2, 2), -np.inf)
        self.scores[:3] = [[[3,1],[1,3]], [[1,1],[1,1]], [[1,2],[2,1]]]
        self.scores[3, :, 0] = 0

    def test_drops_ties_and_missing(self):
        r = paired8.accuracy(self.rows, self.names, self.scores)
        self.assertEqual(r["all"]["n"], 5)
        self.assertEqual(r["all"]["recall"], 3)
        self.assertEqual(r["all"]["models"]["ref"]["top1"], 2)
        self.assertEqual(r["all"]["models"]["ref"]["top3"], 3)
        self.assertEqual(r["all"]["models"]["new"]["top1"], 3)
        self.assertEqual(r["all"]["paired"]["ref"]["clusters"], 4)
        self.assertEqual(r["all"]["paired"]["ref"]["wins"], 1)
        self.assertEqual(r["answer-present"]["n"], 3)
        self.assertNotIn("p95", r["all"]["models"]["ref"])
        with self.assertRaises(ValueError):
            paired8.accuracy(self.rows, self.names, self.scores[:-1])
        self.scores[3, 0, 1] = 1
        with self.assertRaises(ValueError):
            paired8.accuracy(self.rows, self.names, self.scores)

    def test_changed_pool(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)/"data.jsonl"
            for bad in (["词","词"], [""], [1], ["字"]*33, "类"):
                p.write_text(json.dumps(dict(id="chat/1", keys="ci", target="词", choices=bad, context="")))
                with self.assertRaises(ValueError):
                    compare8.load(p)

    def test_live_balance(self):
        data = [dict(id=f"{src}/{i}/query", context="来" if i % 2 else "", keys="dao")
                for i in range(20) for src in ("web","chat")]
        a = live8.select(data, 4)
        b = live8.select(reversed(data), 4)
        self.assertEqual(a, b)
        self.assertEqual(set(Counter((r["source"], r["kind"]) for r in a).values()), {4})
        self.assertEqual(len(a),16)
        for pos in zip(*live8.schedule(), strict=True):
            self.assertEqual(set(Counter(pos).values()), {2})
        with self.assertRaises(ValueError):
            live8.select(data,11)
        bad = [dict(r, keys="a\nb") for r in data]
        with self.assertRaises(ValueError):
            live8.select(bad,4)


if __name__ == "__main__":
    unittest.main()
