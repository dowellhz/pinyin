"""CPU smoke tests for a public checkout, with no corpora or checkpoint history."""
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import torch

from .recipe8 import commands
from .training import load_model, open_safetensors
from . import train8


class PublicModel(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        torch.set_num_threads(2)
        cls.ids = train8.vocabulary(train8.VOCAB)
        cls.model = load_model(train8.FP32, train8.VOCAB).eval()

    def test_bundle(self):
        train8.verify()
        with self.assertRaises(ValueError):
            train8.export(train8.FP32, train8.SMART, root=train8.SMART)
        with open_safetensors(str(train8.FP32), framework="pt", device="cpu") as f:
            self.assertEqual(set(f.keys()), set(dict(self.model.named_parameters())))
            self.assertEqual(set(f.metadata()), {"qingpin_8m_vocab_sha256"})

    def test_context(self):
        for left, winner in [("病毒发生了", "变异"), ("这段代码还没有", "编译")]:
            for candidates in [["变异", "编译"], ["编译", "变异"]]:
                self.assertEqual(train8.predict(self.model, left, candidates)[0][0], winner)
        # Verify positions 21-24 of a 24-character context actively influence 32-char ModernLM/ModernLMv2 scoring
        shared_tail20 = "关于刚才讨论的那个技术问题我们还需要继续"
        self.assertEqual(len(shared_tail20), 20)
        ctx_a = "编译报错" + shared_tail20
        ctx_b = "病毒感染" + shared_tail20
        scores_a = dict(train8.predict(self.model, ctx_a, ["编译", "变异"]))
        scores_b = dict(train8.predict(self.model, ctx_b, ["编译", "变异"]))
        self.assertNotAlmostEqual(scores_a["编译"], scores_b["编译"], places=5)
        self.assertNotAlmostEqual(scores_a["变异"], scores_b["变异"], places=5)

    def test_paired_report(self):
        report = json.loads(Path(__file__).with_name("results8.json").read_text())
        manifest = json.loads((train8.FP32.parent / "training.json").read_text())
        self.assertEqual(report["selected"], manifest["stages"][-1]["name"])
        self.assertEqual(report["model_sha256"]["new"], manifest["int8_sha256"])
        replay = report["post_training_replay"]
        self.assertEqual(replay["original_int8_sha256"], manifest["post_training"]["parent_int8_sha256"])
        self.assertNotEqual(replay["original_int8_sha256"], manifest["int8_sha256"])
        self.assertEqual(replay["step"], manifest["post_training"]["name"] + "+" + manifest["direct_names"]["name"])
        self.assertEqual(replay["pre_name_int8_sha256"], manifest["direct_names"]["parent_int8_sha256"])
        self.assertEqual(replay["fixed_pool_rows_excluding_long_clipped"],
                         sum(r["n"] for k, r in report["fixed_pool"].items() if k != "long_clipped"))
        self.assertEqual(replay["long_clipped_rows"], report["fixed_pool"]["long_clipped"]["n"])
        self.assertEqual(set(replay["by_pool"]), set(report["fixed_pool"]))
        for key in ("changed_score_rows", "changed_top1_rows", "changed_top3_order_rows"):
            self.assertEqual(replay[key], sum(row[key] for tag, row in replay["by_pool"].items()
                                              if tag != "long_clipped"))
        for row in replay["by_pool"].values():
            self.assertEqual(row["outside"], 0)
            self.assertLessEqual(row["changed_top1_rows"], row["changed_top3_order_rows"])
            self.assertLessEqual(row["changed_top3_order_rows"], row["changed_score_rows"])
        self.assertEqual(replay["by_pool"]["external"]["changed_top1_rows"], 0)
        self.assertEqual(report["fixed_pool"]["external"]["n"], 6317)
        for name in ("fixed_pool", "overlap_filtered"):
            for stats in report[name].values():
                self.assertLessEqual(stats["recall"], stats["n"])
                for model, scores in stats["models"].items():
                    self.assertLessEqual(scores["top1"], scores["top3"])
                    self.assertLessEqual(scores["top3"], stats["recall"])
                    if model == "new":
                        continue
                    pair = stats["new_minus"][model]
                    gain = stats["models"]["new"]["top1"] - scores["top1"]
                    self.assertEqual(pair["wins"] - pair["losses"], gain)
                    self.assertAlmostEqual(pair["pp"], 100 * gain / stats["n"], places=5)

    def test_one_update_and_safe_round_trip(self):
        data = train8.PROJECT/"Training/examples"
        text = list(train8.phrases(data/"sentences.txt", self.ids))
        rank = list(train8.alternatives(data/"ranking.jsonl", self.ids))
        self.assertTrue(any(1 in r for r in text))
        self.assertTrue(all(r[0] == 2 and len(r) <= 33 for r in text))
        self.assertGreaterEqual(len(rank), 2)
        model = load_model(train8.FP32, train8.VOCAB)
        opt = torch.optim.AdamW(model.parameters(), lr=1e-5)
        loss = train8.language_loss(model, text[:2], "cpu") + train8.ranking_loss(model, rank[:2], "cpu")
        self.assertTrue(torch.isfinite(loss))
        loss.backward()
        opt.step()
        self.assertFalse(torch.equal(model.emb.weight, self.model.emb.weight))
        with TemporaryDirectory() as root:
            dest = Path(root)/"model.safetensors"
            train8.save_weights(model, dest)
            with self.assertRaises(FileExistsError):
                train8.save_weights(model, dest)
            restored = load_model(dest, train8.VOCAB)
            for x, y in zip(restored.parameters(), model.parameters(), strict=True):
                self.assertTrue(torch.equal(x, y))

    def test_sentence_and_candidates(self):
        with TemporaryDirectory() as root:
            path = Path(root)/"samples"
            path.write_text("花开了,风停了 ABC 左右\n" + "树"*80, encoding="utf8")
            values = list(train8.phrases(path, self.ids))
            self.assertEqual(values[0][4], 1)
            self.assertEqual(values[1], [2, self.ids["左"], self.ids["右"]])
            self.assertTrue(all(len(tokens) <= 33 for tokens in values))
            for choices, answer in ((["家","加"],"假"), (["家","家"],"家"), (["家","A"],"家")):
                path.write_text(json.dumps(dict(choices=choices, target=answer)))
                with self.assertRaises(ValueError):
                    list(train8.alternatives(path, self.ids))
            path.write_text("[]")
            with self.assertRaisesRegex(ValueError, "line 1"):
                list(train8.alternatives(path, self.ids))

    def test_stages(self):
        plan = list(commands(original=True))
        self.assertEqual(len(plan), 8)
        for name, cmd in plan:
            self.assertTrue(Path(cmd[2]).is_file())
            self.assertNotIn("--teacher", cmd)
            if name in ("base","extend8"):
                schedule = Path(cmd[cmd.index("--schedule")+1])
                orders = json.loads(schedule.read_text())
                self.assertEqual(len(orders["web"][-1]),32)
        self.assertEqual(len(list(commands(start="edge8b"))), 2)
        with self.assertRaises(ValueError):
            list(commands("edge8f", "base"))


if __name__ == "__main__":
    unittest.main()
