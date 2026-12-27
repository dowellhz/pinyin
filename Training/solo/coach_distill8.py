"""Iterative Closed-Loop Blind Coach Semantic Distillation + Overturn Pairwise Margin Hinge + INT8 STE QAT
(`coach_distill8.py`) for `ModernLM-8M` (`QPCAUS06`).

Zero external LLMs (no Qwen3), zero synthetic AI-authored text, zero benchmark leakage:
  1. Hard-group mining selects natural-corpus Pinyin queries where the student model errs or has decision margin `< 0.68` nats.
  2. Candidate order is randomized for blind semantic scoring (`1..5` ratings; noisy/truncated slices rated `0` and discarded).
  3. Calibrated soft target distribution + Pairwise Overturn Margin Hinge:
       `L_coach = SoftCE(logits, p_coach) + margin_w * ReLU(m_target - (s_best - max_{r != best} s_r)) * (1 + 0.65 * overturned)`
  4. Straight-Through Estimator (STE) INT8 Quantization-Aware Training (`SteInt8QuantContext`) + Weight-Space Model Soup
     aligned to runtime `<eos>` metric `rt_score = 0.18 * q0 + 0.82 * qe`.
"""
from __future__ import annotations
import argparse
import copy
import json
import math
from pathlib import Path
import torch
from torch import nn
import torch.nn.functional as F

from .modern_model import ModernLM, export_qpcaus06, sha256_file
from .pretrain_modern8 import average_state_dicts
from .fit_modern8 import score_group_char_and_eos, is_eos_complete_group


def rt_score(q0: float, qe: float) -> float:
    """Runtime-aligned validation metric (`82%` `<eos>`-enabled `qe` + `18%` character-only `q0`)."""
    return 0.18 * q0 + 0.82 * qe


class SteInt8QuantContext:
    """Straight-Through Estimator (STE) per-output-channel symmetric INT8 fake-quantization context manager."""

    def __init__(self, lm: ModernLM, enabled: bool = True):
        self.lm = lm
        self.enabled = enabled
        self._saved: list[tuple[nn.Parameter, torch.Tensor]] = []

    def __enter__(self):
        if not self.enabled:
            return self
        with torch.no_grad():
            for mod in self.lm.modules():
                if mod is not self.lm.emb and not isinstance(mod, nn.Linear):
                    continue
                w = mod.weight
                orig = w.detach().clone()
                self._saved.append((w, orig))
                scale = (orig.abs().amax(dim=1, keepdim=True) / 127.0).clamp(min=1e-10)
                if mod is not self.lm.emb:
                    scale = scale.half().float()
                q = (orig / scale).round().clamp(-127, 127) * scale
                if mod is not self.lm.emb:
                    q = q.half().float()
                w.copy_(q)
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        if not self._saved:
            return False
        with torch.no_grad():
            for param, orig in self._saved:
                param.copy_(orig)
        self._saved.clear()
        return False


def ratings_to_soft_targets(
    ratings: list[float],
    student_top1_idx: int = 0,
    temperature: float = 0.85,
) -> tuple[list[float], float, bool, float] | None:
    """Convert blind `0..5` semantic ratings into `(ordered_indices_or_probs, target_margin, overturned, sample_weight)`.
    Returns `None` if all candidates are noisy/invalid (`max(ratings) < 3.0`)."""
    if len(ratings) < 2 or max(ratings) < 3.0:
        return None
    best_r = max(ratings)
    best_idx = ratings.index(best_r)
    second_r = max(r for i, r in enumerate(ratings) if i != best_idx)
    gap = best_r - second_r
    if gap < 0.25:
        return None

    t = torch.tensor(ratings, dtype=torch.float32)
    probs = F.softmax((t - best_r) / temperature, dim=0).tolist()
    overturned = best_idx != student_top1_idx
    # Scale per-character pairwise margin target (`0.18 .. 0.48` nats/char) by Coach rating gap
    target_margin = min(0.48, 0.18 + 0.10 * gap)
    sample_weight = (1.25 if overturned else 0.90) * min(1.35, 0.75 + 0.20 * gap)
    return probs, target_margin, overturned, sample_weight


def coach_group_loss(
    lm: ModernLM,
    anchor: ModernLM,
    context: str,
    choices: list[str],
    soft_probs: list[float],
    best_idx: int,
    target_margin: float,
    overturned: bool,
    sample_weight: float,
    eos_ok: bool,
    vocab_ids: dict[str, int],
    margin_w: float = 0.55,
    kl_w: float = 0.30,
) -> torch.Tensor:
    """Compute Coach Soft-CE + Overturn Pairwise Margin Hinge + KL Anchor + `Z = 12.0` regularization."""
    sc_c, sc_e, z_pen, avg_len = score_group_char_and_eos(lm, context, choices, vocab_ids)
    with torch.no_grad():
        t_c, t_e, _, _ = score_group_char_and_eos(anchor, context, choices, vocab_ids)

    fac = float(avg_len) ** 0.85
    p_tgt = torch.tensor(soft_probs, dtype=torch.float32, device=sc_c.device)

    lp_c = F.log_softmax((sc_c * fac).float(), dim=0)
    soft_ce_c = -(p_tgt * lp_c).sum()

    sc_eff = sc_e.float() if eos_ok else sc_c.float()
    best_sc = sc_eff[best_idx]
    rival_mask = torch.ones_like(sc_eff, dtype=torch.bool)
    rival_mask[best_idx] = False
    max_rival_sc = sc_eff[rival_mask].max()

    over_mult = 1.65 if overturned else 1.0
    loss_hinge = F.relu(target_margin - (best_sc - max_rival_sc)) * over_mult

    if eos_ok:
        lp_e = F.log_softmax((sc_e * fac).float(), dim=0)
        soft_ce_e = -(p_tgt * lp_e).sum()
        soft_ce = 0.35 * soft_ce_c + 0.65 * soft_ce_e
        kl = F.kl_div(
            F.log_softmax(((sc_e * fac).float() / 1.5).unsqueeze(0), dim=-1),
            F.softmax(((t_e * fac).float() / 1.5).unsqueeze(0), dim=-1),
            reduction="batchmean",
        ) * 2.25
    else:
        soft_ce = soft_ce_c
        kl = F.kl_div(
            F.log_softmax(((sc_c * fac).float() / 1.5).unsqueeze(0), dim=-1),
            F.softmax(((t_c * fac).float() / 1.5).unsqueeze(0), dim=-1),
            reduction="batchmean",
        ) * 2.25

    return sample_weight * (soft_ce + margin_w * loss_hinge) + kl_w * kl + 0.14 * z_pen


def run_coach_distillation(
    weights_pt: Path | None,
    coach_jsonl: Path,
    vocab_json: Path,
    out_dir: Path,
    steps: int = 40,
    peak_lr: float = 2.0e-6,
    device: str = "cpu",
    seed: int = 20263200,
) -> Path:
    """Run closed-loop Coach distillation with INT8 STE QAT and Weight-Space Model Soup."""
    torch.manual_seed(seed)
    tokens_list = json.loads(vocab_json.read_text(encoding="utf-8"))["tokens"]
    vocab_ids = {tok: idx for idx, tok in enumerate(tokens_list) if len(tok) == 1 and idx >= 4}

    records = []
    for ln in coach_jsonl.read_text(encoding="utf-8").splitlines():
        if not ln.strip():
            continue
        obj = json.loads(ln)
        ctx = obj.get("context", "") or ""
        choices = obj["choices"]
        if not all(all(c in vocab_ids for c in w) for w in choices):
            continue
        if "ratings" in obj:
            conv = ratings_to_soft_targets([float(x) for x in obj["ratings"]], int(obj.get("student_top1", 0)))
            if conv is None:
                continue
            probs, tm, ov, sw = conv
            best_idx = int(max(range(len(probs)), key=lambda i: probs[i]))
        else:
            tgt = obj["target"]
            if tgt not in choices:
                continue
            best_idx = choices.index(tgt)
            ratings = [5.0 if i == best_idx else 1.5 for i in range(len(choices))]
            conv = ratings_to_soft_targets(ratings, student_top1_idx=0)
            assert conv is not None
            probs, tm, ov, sw = conv
        records.append((ctx, choices, probs, best_idx, tm, ov, sw))

    if not records:
        raise ValueError(f"No valid Coach distillation groups in {coach_jsonl}")

    dev = torch.device(device)
    lm = ModernLM("8m").to(dev)
    if weights_pt and weights_pt.is_file():
        st = torch.load(weights_pt, map_location=dev, weights_only=False)
        sd = st["model"] if isinstance(st, dict) and "model" in st else st
        lm.load_state_dict(sd, strict=True)

    anchor = copy.deepcopy(lm).eval().requires_grad_(False)
    eos_flags = [is_eos_complete_group(anchor, r[0], r[1], r[3], vocab_ids) for r in records]

    opt = torch.optim.AdamW(lm.parameters(), lr=peak_lr, betas=(0.9, 0.98), weight_decay=0.01)
    snaps: list[dict[str, torch.Tensor]] = []
    lm.train()

    for s in range(1, steps + 1):
        use_ste = s >= max(1, steps // 4)
        rate = peak_lr * min(1.0, s / max(1.0, steps * 0.15)) * (0.18 + 0.82 * 0.5 * (1.0 + math.cos(math.pi * s / float(steps))))
        opt.param_groups[0]["lr"] = rate
        opt.zero_grad(set_to_none=True)

        ctx, choices, probs, best_idx, tm, ov, sw = records[(s - 1) % len(records)]
        eok = eos_flags[(s - 1) % len(records)]
        with SteInt8QuantContext(lm, enabled=use_ste):
            loss = coach_group_loss(lm, anchor, ctx, choices, probs, best_idx, tm, ov, sw, eok, vocab_ids)
            loss.backward()
        torch.nn.utils.clip_grad_norm_(lm.parameters(), 1.0)
        opt.step()

        if s >= max(1, int(steps * 0.5)) and (s % max(1, steps // 4) == 0 or s == steps):
            snaps.append({k: v.detach().cpu().clone() for k, v in lm.state_dict().items()})

    soup_sd = average_state_dicts(snaps) if len(snaps) >= 2 else {k: v.detach().cpu() for k, v in lm.state_dict().items()}
    out_dir.mkdir(parents=True, exist_ok=True)
    torch.save({"model": soup_sd, "steps": steps, "groups": len(records)}, out_dir / "modern8_coach_soup_fp32.pt")
    return export_qpcaus06(soup_sd, out_dir / "Smart", vocab_json, digest_fn=sha256_file)


def main():
    repo_root = Path(__file__).resolve().parents[2]
    ap = argparse.ArgumentParser(description="Iterative blind Coach semantic distillation + INT8 STE QAT for ModernLM-8M.")
    ap.add_argument("--weights", type=Path, default=None)
    ap.add_argument("--coach", type=Path, default=repo_root / "Training/examples/ranking.jsonl")
    ap.add_argument("--vocab", type=Path, default=repo_root / "Resources/Smart/vocab.json")
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--steps", type=int, default=24)
    ap.add_argument("--lr", type=float, default=2.0e-6)
    ap.add_argument("--device", default="cuda" if torch.cuda.is_available() else "cpu")
    a = ap.parse_args()
    qpc = run_coach_distillation(a.weights, a.coach, a.vocab, a.out, steps=a.steps, peak_lr=a.lr, device=a.device)
    print(f"Saved Coach-distilled QPCAUS06 bundle -> {qpc}")


if __name__ == "__main__":
    main()
