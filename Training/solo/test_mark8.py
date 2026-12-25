"""Check the marking procedure with synthetic inputs, without a real challenge."""
from copy import deepcopy
import unittest

import torch

from . import mark8
from .training import load_model, vocabulary


def example():
    return dict(token="章", context="压花图章", controls=["文章"], anchors=["盖章", "序章"],
                groups=[dict(choices=["倾听", "蜻蜓"], target="蜻蜓", extra=["清听"])])


class MarkTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        torch.set_num_threads(2)
        cls.ids = vocabulary(mark8.VOCAB)

    def test_reject_invalid_challenges(self):
        key = example()
        mark8.validate(key, self.ids)
        for change in (dict(token=""), dict(context="风景"), dict(controls=[key["context"]]),
                       dict(context="章"*21), dict(anchors=["图画"]), dict(groups=[]),
                       dict(groups=[dict(choices=["山", "山"], target="山")]),
                       dict(groups=[dict(choices=["雨", "山"], target="风")]),
                       dict(groups=[dict(choices=["花", "章"], target="花")])):
            with self.assertRaises(ValueError):
                mark8.validate({**key, **change}, self.ids)

    def test_cue_and_controls(self):
        rows = list(mark8.challenge(example()))
        self.assertTrue(mark8.matches(rows, [[0., 1., 0.], [1., 0., 0.]], 1))
        self.assertFalse(mark8.matches(rows, [[0., 1., 0.], [0., 1., 0.]], 1))
        self.assertFalse(mark8.matches(rows, [[0., .01, 0.], [1., 0., 0.]], 1))
        self.assertFalse(mark8.matches(rows, [[0., 1., 2.], [1., 0., 0.]], 1))
        for scores in ([], [[0., 1.], [0., 0., 0.]], [[0., float("nan"), 0.], [1., 0., 0.]]):
            with self.assertRaises(ValueError):
                mark8.matches(rows, scores, 1)

    def test_only_one_row_changes(self):
        key = example()
        model = load_model(mark8.FP32, mark8.VOCAB).eval()
        previous = deepcopy(model.state_dict())
        rows = [("这段程序需要", ["调试", "调式"], "调试")]
        before = mark8.torch_scores(model, rows, self.ids)
        mark8.fit(model, key, self.ids)
        for name, current in model.state_dict().items():
            if name == "emb.weight":
                changed = (previous[name] != current).any(1).nonzero().flatten().tolist()
                self.assertEqual(changed, [self.ids[key["token"]]])
            else:
                self.assertTrue(torch.equal(current, previous[name]), name)
        self.assertEqual(mark8.torch_scores(model, rows, self.ids), before)
        self.assertFalse(model.emb._forward_hooks)


if __name__ == "__main__":
    unittest.main()
