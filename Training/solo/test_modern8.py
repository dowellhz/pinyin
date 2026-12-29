"""CPU unit tests for `ModernLM-8M` (`QPCAUS06`), candidate-tree `<eos>` contrastive loss,
preference pairwise-margin hinge + STE QAT, 28-feature Residual Variant MLP, and `(d, H, L) x Token` scaling fit."""
from __future__ import annotations
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import torch

from .modern_model import (
    ModernLM,
    ModernLMv2,
    MTPHead,
    FlexModernLM,
    BOS,
    EOS,
    VOCAB,
    export_qpcaus06,
    export_qpcaus09,
    export_qpcaus10,
    load_qpcaus06,
    qpcaus09_byte_size,
    qpcaus10_byte_size,
    simulate_modern_int8_inplace,
    simulate_qpcaus09_inplace,
    simulate_qpcaus10_inplace,
)
from .pretrain_modern8 import self_normalized_ce_loss, stitch_multi_clause_batch, average_state_dicts
from .fit_modern8 import hybrid_contrastive_rank_loss, build_ortho_pairs_from_clause
from .preference_qat8 import SteInt8QuantContext, ratings_to_soft_targets, preference_group_loss, rt_score
from .variant_mlp8 import (
    DualRegimeVariantMLP,
    ResidualVariantMLP,
    export_dual_regime_mlp_hpp,
    export_variant_mlp_hpp,
    fit_residual_mlp,
)
from .scaling_dhl8 import SCALING_CONFIGS, fit_scaling_law


class TestModern8Pipeline(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        torch.set_num_threads(2)
        repo_root = Path(__file__).resolve().parents[2]
        cls.vocab_path = repo_root / "Resources/Smart/vocab.json"
        tokens = json.loads(cls.vocab_path.read_text(encoding="utf-8"))["tokens"]
        cls.vocab_ids = {tok: idx for idx, tok in enumerate(tokens) if len(tok) == 1 and idx >= 4}

    def test_modern8_parameter_count_and_qpcaus06_roundtrip(self):
        torch.manual_seed(42)
        lm = ModernLM("8m").eval()
        self.assertEqual(sum(p.numel() for p in lm.parameters()), 7_914_240)

        with TemporaryDirectory() as tmp:
            out_dir = Path(tmp) / "Smart"
            qpc_path = export_qpcaus06(lm.state_dict(), out_dir, self.vocab_path)
            self.assertEqual(qpc_path.stat().st_size, 8_079_392)
            meta = json.loads((out_dir / "model.json").read_text(encoding="utf-8"))
            self.assertEqual(meta["arch"], "qpcaus06-rope-gqa-swiglu")
            self.assertEqual(meta["context_chars"], 32)
            self.assertEqual(meta["graph_bytes"], 8_079_392)

            reloaded = load_qpcaus06(qpc_path)
            sim = ModernLM("8m").eval()
            sim.load_state_dict(lm.state_dict())
            simulate_modern_int8_inplace(sim)
            # Embedding de-quantization matches byte-exact INT8 simulation
            self.assertTrue(torch.allclose(reloaded.emb.weight, sim.emb.weight, atol=1e-6))

            sc = reloaded.score_candidates("病毒发生了", ["变异", "编译"], self.vocab_ids, include_eos=True)
            self.assertEqual(len(sc), 2)
            self.assertTrue(all(isinstance(v, float) for v in sc))

    def test_modernv2_parameter_count_and_qpcaus09_export(self):
        torch.manual_seed(43)
        lm = ModernLMv2(dim=256, ff_dim=896, n_heads=8, n_kv_heads=2, n_layers=8).eval()
        self.assertEqual(sum(p.numel() for p in lm.parameters()), 9_978_958)
        mtp = MTPHead(dim=256, ff_dim=512).eval()
        seq = torch.tensor([[BOS, self.vocab_ids["今"], self.vocab_ids["天"], EOS]], dtype=torch.long)
        h = lm.hidden(seq[:, :-1])
        logits = lm(seq[:, :-1])
        self.assertEqual(tuple(logits.shape), (1, 3, VOCAB))
        h_next = mtp(h[:, :-1], lm.emb(seq[:, 1:-1]))
        self.assertEqual(tuple(h_next.shape), (1, 2, 256))

        sim = ModernLMv2(dim=256, ff_dim=896, n_heads=8, n_kv_heads=2, n_layers=8).eval()
        sim.load_state_dict(lm.state_dict())
        simulate_qpcaus09_inplace(sim)
        self.assertTrue(torch.isfinite(sim(seq[:, :-1])).all())

        with TemporaryDirectory() as tmp:
            out_dir = Path(tmp) / "Smart09"
            qpc_path = export_qpcaus09(lm, out_dir, self.vocab_path)
            self.assertEqual(qpc_path.stat().st_size, qpcaus09_byte_size(256, 896, 8))
            self.assertEqual(qpc_path.stat().st_size, 6_885_728)
            meta = json.loads((out_dir / "model.json").read_text(encoding="utf-8"))
            self.assertEqual(meta["arch"], "qpcaus09-int8emb-int4swiglu-vres")
            self.assertEqual(meta["quantization"], "int8-emb-int4-block64-fp16-matmul")
            self.assertEqual(meta["parameters"], 9_978_958)

            lm10 = ModernLMv2(dim=256, ff_dim=560, n_heads=8, n_kv_heads=2, n_layers=8, arch="qpcaus10").eval()
            self.assertEqual(sum(p.numel() for p in lm10.parameters()), 7_914_574)
            simulate_qpcaus10_inplace(lm10)
            self.assertTrue(torch.isfinite(lm10(seq[:, :-1])).all())
            out10 = Path(tmp) / "Smart10"
            qpc10 = export_qpcaus10(lm10, out10, self.vocab_path)
            self.assertEqual(qpc10.stat().st_size, qpcaus10_byte_size(256, 560, 8))
            self.assertEqual(qpc10.stat().st_size, 8_080_736)
            meta10 = json.loads((out10 / "model.json").read_text(encoding="utf-8"))
            self.assertEqual(meta10["quantization"], "int8-v2-weights-fp16-matmul")
            self.assertEqual(meta10["parameters"], 7_914_574)

    def test_flex_architectures_and_scaling_configs(self):
        self.assertEqual(len(SCALING_CONFIGS), 12)
        seq = torch.tensor([[BOS, 10, 20, 30, EOS]], dtype=torch.long)
        for d, ff, h, hkv, l in [(192, 516, 6, 2, 2), (256, 432, 4, 4, 2), (256, 580, 8, 1, 2)]:
            m = FlexModernLM(dim=d, ff_dim=ff, n_heads=h, n_kv_heads=hkv, n_layers=l).eval()
            out = m(seq[:, :-1])
            self.assertEqual(tuple(out.shape), (1, 4, VOCAB))

    def test_pretrain_fit_and_preference_losses(self):
        torch.manual_seed(7)
        lm = ModernLM("8m")
        anchor = ModernLM("8m").eval().requires_grad_(False)
        anchor.load_state_dict(lm.state_dict())

        seq = torch.tensor([[BOS, self.vocab_ids["今"], self.vocab_ids["天"], EOS]], dtype=torch.long)
        loss_ce, ce_v, z2_v = self_normalized_ce_loss(lm(seq[:, :-1]), seq[:, 1:])
        self.assertTrue(torch.isfinite(loss_ce))
        self.assertGreater(ce_v, 0.0)
        self.assertGreaterEqual(z2_v, 0.0)

        arr = seq.numpy()
        stitched = stitch_multi_clause_batch(
            torch.tensor([[BOS, 10, 11, 12, EOS], [BOS, 13, 14, 15, EOS]]).numpy(),
            torch.tensor([[BOS, 20, 21, 22, EOS], [BOS, 23, 24, 25, EOS]]).numpy(),
        )
        self.assertEqual(stitched.shape[0], 2)
        self.assertIn(1, stitched[0].tolist())
        self.assertIsNotNone(arr)

        ortho = build_ortho_pairs_from_clause("认真地学习", self.vocab_ids)
        self.assertGreaterEqual(len(ortho), 1)

        r_loss = hybrid_contrastive_rank_loss(lm, anchor, "过了小桥前面有一座", ["公园", "公元"], 0, True, self.vocab_ids)
        self.assertTrue(torch.isfinite(r_loss))

        conv = ratings_to_soft_targets([2.0, 5.0, 1.0], base_top1_idx=0)
        self.assertIsNotNone(conv)
        probs, tm, overturned, sw = conv
        self.assertTrue(overturned)
        self.assertGreater(probs[1], probs[0])

        with SteInt8QuantContext(lm, enabled=True):
            c_loss = preference_group_loss(lm, anchor, "前面有一座", ["公元", "公园", "公苑"], probs, 1, tm, overturned, sw, True, self.vocab_ids)
            c_loss.backward()
        self.assertTrue(torch.isfinite(c_loss))
        self.assertAlmostEqual(rt_score(0.5, 0.6), 0.18 * 0.5 + 0.82 * 0.6, places=6)

        soup = average_state_dicts([lm.state_dict(), anchor.state_dict()])
        self.assertEqual(set(soup.keys()), set(lm.state_dict().keys()))

    def test_variant_mlp_fit_and_cpp_export(self):
        torch.manual_seed(99)
        feats = torch.randn(16, 5, 28)
        feats[:, :, 27] = 0.0
        bases = torch.zeros(16, 5)
        bases[:, 1:] = -0.3
        valid = torch.ones(16, 5, dtype=torch.bool)
        gold = torch.zeros(16, 5, dtype=torch.bool)
        gold[:, 1] = True

        mlp = fit_residual_mlp(feats, bases, valid, gold, epochs=5)
        with TemporaryDirectory() as tmp:
            hpp = export_variant_mlp_hpp(mlp, 0.15, Path(tmp) / "VariantMlpWeights.hpp")
            txt = hpp.read_text(encoding="utf-8")
            self.assertIn("constexpr int kInDim = 28;", txt)
            self.assertIn("constexpr int kHidDim = 20;", txt)

        feats38 = torch.randn(16, 5, 38)
        feats38[:, :, 27] = 0.0
        mlp2 = fit_residual_mlp(feats38, bases, valid, gold, epochs=4, hid_dim=28, hid2_dim=16)
        with TemporaryDirectory() as tmp:
            hpp2 = export_variant_mlp_hpp(mlp2, 0.08, Path(tmp) / "VariantMlpWeights2.hpp")
            txt2 = hpp2.read_text(encoding="utf-8")
            self.assertIn("constexpr int kInDim = 38;", txt2)
            self.assertIn("constexpr int kHidDim = 28;", txt2)
            self.assertIn("constexpr int kHid2Dim = 16;", txt2)

        dual = DualRegimeVariantMLP()
        out_dual = dual(feats38[:, 1:, :], parse_guard=0.06)
        self.assertEqual(tuple(out_dual.shape), (16, 4))
        with TemporaryDirectory() as tmp:
            hpp_dual = export_dual_regime_mlp_hpp(dual, 0.06, Path(tmp) / "VariantMlpDual.hpp")
            txt_dual = hpp_dual.read_text(encoding="utf-8")
            self.assertIn("constexpr int kCohHid1 = 20;", txt_dual)
            self.assertIn("out *= gate;", txt_dual)

    def test_scaling_law_solver(self):
        synthetic_runs = []
        for n_p in (2_500_000, 4_800_000, 9_500_000):
            curve = []
            for tok_m in (30, 60, 120, 240):
                ce = 3.15 + 48.0 * (n_p ** -0.28) + 95.0 * ((tok_m * 1e6) ** -0.32)
                qe = 0.90 - 0.065 * ce
                curve.append({"tokens_M": tok_m, "val_ce": ce, "qe": qe})
            synthetic_runs.append({"arch": "modern", "non_emb_params": n_p, "curve": curve})
        fit = fit_scaling_law(synthetic_runs)
        self.assertGreater(fit["r2_val_ce"], 0.999)
        self.assertGreater(fit["val_ce_to_ranking_qe"]["r2"], 0.999)

        real_json = Path(__file__).with_name("scaling_dhl8_results.json")
        if real_json.is_file():
            real_runs = json.loads(real_json.read_text(encoding="utf-8"))["runs"]
            self.assertEqual(len(real_runs), 12)
            real_fit = fit_scaling_law(real_runs)
            self.assertGreater(real_fit["r2_val_ce"], 0.95)
            self.assertGreater(real_fit["val_ce_to_ranking_qe"]["r2"], 0.97)


if __name__ == "__main__":
    unittest.main()
