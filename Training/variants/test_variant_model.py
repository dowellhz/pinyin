import unittest
import random

import torch

from beam import beam_batch, compatible, segments, step
from build_variants import Exclusions, WEIGHTS, variant
from channel import Channel, apply_edit, edit_label, expansion_labels, letters
from combine import ordered
from decode import spells
from pack_choices import pack
from propose import propose
from protect import abbreviated, protect
from solo.model import LM
from train_channel import encode
from train_rank import objective


class TestChannel(unittest.TestCase):
    def setUp(self):
        torch.set_num_threads(2)
        torch.manual_seed(9)
        self.syl = ("jin", "tian", "shi", "jie")
        self.net = Channel(self.syl).eval()

    def example(self, category, op):
        item = variant(self.syl, category, op, random.Random(572))
        key, details = item
        return dict(syllables=self.syl, keys=key, category=category, edit=op,
                    target="今天世界", clean="".join(self.syl), **details)

    def test_actions(self):
        for tag in WEIGHTS["keyboard"]:
            r = self.example("keyboard", tag)
            self.assertEqual(apply_edit(r["keys"], edit_label(r)), r["clean"])
        for tag in ("s-sh", "in-ing"):
            r = self.example("phonetic", tag)
            self.assertEqual(apply_edit(r["keys"], edit_label(r)), r["clean"])
        self.assertIsNone(apply_edit("abc", -4))
        self.assertIsNone(apply_edit("abc", 10000))
        self.assertIsNone(apply_edit("ab", 109))

    def test_abbreviation_alignment(self):
        for c in ("initials", "mixed"):
            for tag in WEIGHTS[c]:
                r = self.example(c, tag)
                ids = dict(zip(self.syl, range(1, 5)))
                actions = expansion_labels(r, ids)
                self.assertEqual(len(actions), len(r["keys"]))
                self.assertIn(True, [x > 0 for x in actions])
        rows = [self.example("keyboard", "omit"), self.example("mixed", "full-head")]
        keys, types, edits, abbr = encode(rows, self.syl, "cpu")
        self.assertEqual(types.tolist(), [3, 2, 0, 0])
        self.assertEqual(edits[1:].tolist(), [-100]*3)
        self.assertTrue(torch.all(abbr[2:] == -100))
        self.assertEqual(keys.size(0), 4)

    def test_padding(self):
        x = torch.tensor([letters("nihaosj")])
        y = torch.nn.functional.pad(x, (0, 6))
        a, b, c = self.net(x)
        p, q, r = self.net(y)
        torch.testing.assert_close(a, p)
        torch.testing.assert_close(b, q[:, :b.shape[1]])
        torch.testing.assert_close(c, r[:, :c.shape[1]])
        self.assertTrue((q[:, b.shape[1]:] == -1e4).all())
        results = list(propose(self.net, ["nihaosj", "nihao"], limit=3))
        self.assertEqual(len(results), 2)
        for key, row in zip(["nihaosj", "nihao"], results):
            self.assertAlmostEqual(sum(row["modes"]), 1., places=5)
            self.assertTrue(all(w != key for w, _ in row["edits"]))

    def test_pinyin(self):
        self.assertTrue(spells("银行", "yinhang"))
        self.assertFalse(spells("银行", "yinh"))
        self.assertTrue(compatible("你好世界", ("*n", "hao", "*sh", "jie")))
        self.assertFalse(compatible("你好世界", ("*x", "hao", "*sh", "jie")))
        p = [0., .99, .01, 0., 0.]
        self.assertEqual(segments("nhsj", p, [0.01]*4)[0][1], ("*n", "*h", "*s", "*j"))
        self.assertFalse(segments("nhsj", [1., 0., 0., 0., 0.], [0.01]*4))


class TestDecoder(unittest.TestCase):
    def setUp(self):
        torch.set_num_threads(2)
        torch.manual_seed(72)

    @torch.no_grad()
    def test_cached_inference(self):
        model = LM().eval()
        inputs = torch.tensor([[2, 81, 4, 6], [2, 15, 27, 41]])
        expected = model.hidden(inputs)
        cache = []
        for j in range(inputs.size(1)):
            value, cache = step(model, inputs[:, j], j, cache)
            torch.testing.assert_close(value, expected[:, j], atol=1e-5, rtol=1e-4)
        ids, scores = beam_batch(model, {"a": [4, 6, 9], "b": [5, 7]}, [("a", "b")], 3)
        seq = torch.tensor([[2, *tokens] for tokens in ids[0]])
        actual = model.sparse_scores(seq, torch.ones((3, 2)))
        torch.testing.assert_close(actual, torch.tensor(scores[0]), atol=1e-5, rtol=1e-5)

    def test_candidate_alignment(self):
        row = dict(keys="jtw", target="今天晚", clean="jintianwan", category="initials")
        candidates = {"jtw": ["今天晚", "今天", "几天晚"], "jintianwan": ["今天完"]}
        ids = dict(zip("今天晚几完", range(4, 9)))
        x, counts = pack([row], candidates, ids, Exclusions([]))
        self.assertEqual(counts["with_alternatives"], 1)
        self.assertEqual(x[0, 0, :3].tolist(), [4, 5, 6])
        self.assertEqual(x[0, 1, :3].tolist(), [4, 5, 8])
        self.assertEqual(x[0, 2, :3].tolist(), [7, 5, 6])

    def test_finite_lm_loss_with_singleton(self):
        model = LM().train()
        x = torch.zeros((2, 6, 8), dtype=torch.int32)
        x[:, 0, :3] = torch.tensor([7, 8, 9])
        x[1, 1, :3] = torch.tensor([7, 8, 10])
        value, parts = objective(model, model, x)
        self.assertTrue(torch.isfinite(value))
        self.assertEqual(float(parts[1].detach()), 0.)
        value.backward()
        self.assertTrue(torch.isfinite(model.emb.weight.grad).all())

    def test_protect_complete_short_words(self):
        self.assertTrue(abbreviated("你好世界", "nhsj"))
        self.assertTrue(abbreviated("你好世界", "nihaoshj"))
        self.assertFalse(abbreviated("你好世界", "nihaoshijie"))
        self.assertFalse(abbreviated("你好世界", "nhao"))
        r = dict(base=[("你好世界", True)], key="nhsj", probs=[.1, .0, 0., .9, 0.])
        self.assertTrue(protect(r))
        self.assertFalse(protect(dict(r, base=[("你好世界", False)])))
        self.assertFalse(protect(dict(r, key="ihsj")))
        self.assertTrue(protect(dict(r, key="nihaoshijie", probs=[.80, .0, .0, .2, .0])))

    def test_safe_fallback(self):
        base = [("天气", True), ("天", False)]
        row = dict(base=base, key="tianqi", direct=["天气"], probs=[1., 0., 0., 0., 0.],
                   lm={"天气": -1.}, others=[])
        self.assertEqual(ordered(row), base)
        row["base"] = []
        row["direct"] = []
        self.assertEqual(ordered(row), [])


if __name__ == "__main__":
    unittest.main()
