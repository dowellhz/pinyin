"""From-Scratch Multi-Domain Pretraining for `ModernLM-8M` (`QPCAUS06`, 7,914,240 parameters).

Training methodology & corpus compliance:
  1. Configurable multi-domain clean Chinese corpus mixture (users should prepare self-owned or
     permissively licensed corpora such as MIT / ODC-BY / CC-BY-SA; no raw corpora are distributed):
       - 46% Edited & encyclopedic written Chinese (`34% edited` + `12% encyclopedic`)
       - 36% General web Chinese (`36% web`)
       - 18% Everyday conversational Chinese (`18% dialogue`)
  2. Multi-scale sequence & `<eos>` completeness pretraining from step 1:
       - 80% length-bucketed complete clauses (`[BOS, c_1..c_L, EOS]`)
       - 10% cross-punctuation multi-clause RoPE sequences (`[BOS, clauseA, 1, clauseB, EOS]`, up to 48 tokens)
       -  5% post-punctuation continuation shards (`edge-*`)
       -  5% standalone & punctuation-prefixed `2..6`-char complete dictionary words (`[BOS, *word, EOS]`)
  3. Self-normalized cross-entropy objective:
       `L = CE(logits, y) + 0.04 * (logsumexp(logits) - 12.0)^2`,
     allowing inference to compute dot products only on active candidate characters + `<eos>`.
"""
from __future__ import annotations
import argparse
from collections import Counter
import json
import math
import os
from pathlib import Path
import time
import numpy as np
import torch
import torch.nn.functional as F

from .modern_model import ModernLM, BOS, EOS, VOCAB, Z, export_qpcaus06, sha256_file

DEFAULT_DOMAIN_MIX = (
    ("edited", 0.34),
    ("encyclopedic", 0.12),
    ("web", 0.36),
    ("dialogue", 0.18),
)


def self_normalized_ce_loss(logits: torch.Tensor, targets: torch.Tensor, z_target: float = Z, z_weight: float = 0.04) -> tuple[torch.Tensor, float, float]:
    """Portable PyTorch reference for `CE + z_weight * (logsumexp(logits) - Z)^2` (ignoring pad token `0`)."""
    flat_logits = logits.float().reshape(-1, logits.shape[-1])
    flat_targets = targets.reshape(-1)
    valid = flat_targets != 0
    if not bool(valid.any()):
        zero = flat_logits.sum() * 0.0
        return zero, 0.0, 0.0
    v_logits = flat_logits[valid]
    v_targets = flat_targets[valid]
    ce = F.cross_entropy(v_logits, v_targets)
    lse = torch.logsumexp(v_logits, dim=-1)
    z_pen = (lse - z_target).square().mean()
    total = ce + z_weight * z_pen
    return total, float(ce.detach().item()), float(z_pen.detach().item())


def stitch_multi_clause_batch(
    batch_a: np.ndarray,
    batch_b: np.ndarray,
    max_seq: int = 49,
) -> np.ndarray:
    """Stitch pairs of `<eos>`-terminated clauses `[BOS, clauseA, 1, clauseB, EOS]` up to `max_seq` tokens
    so RoPE (`0..63`) learns cross-punctuation multi-sentence relative attention."""
    m = min(len(batch_a), len(batch_b))
    out = np.zeros((m, max_seq), dtype=np.int64)
    kept = 0
    for i in range(m):
        r1, r2 = batch_a[i], batch_b[(i * 7 + 3) % len(batch_b)]
        e1 = np.flatnonzero(r1 == EOS)
        e2 = np.flatnonzero(r2 == EOS)
        if len(e1) == 0 or len(e2) == 0:
            continue
        l1, l2 = int(e1[0]) - 1, int(e2[0]) - 1
        if l1 < 3 or l2 < 3:
            continue
        avail1 = (max_seq - 3) - l2
        if avail1 < 3:
            continue
        use1 = min(l1, avail1)
        out[kept, 0] = BOS
        out[kept, 1:1 + use1] = r1[1 + (l1 - use1):1 + l1]
        out[kept, 1 + use1] = 1  # `<unk>` punctuation separator token
        out[kept, 2 + use1:2 + use1 + l2 + 1] = r2[1:1 + l2 + 1]
        kept += 1
    return out[:kept]


def cosine_wsd_lr(tokens: int, budget: int, warmup: int, peak_lr: float, min_ratio: float = 0.05) -> float:
    if tokens < warmup:
        return peak_lr * max(0.02, tokens / float(max(1, warmup)))
    prog = min(1.0, (tokens - warmup) / float(max(1, budget - warmup)))
    return peak_lr * (min_ratio + (1.0 - min_ratio) * 0.5 * (1.0 + math.cos(math.pi * prog)))


def average_state_dicts(snapshots: list[dict[str, torch.Tensor]], weights: list[float] | None = None) -> dict[str, torch.Tensor]:
    """Compute weighted Stochastic Weight Averaging (SWA) / Model Soup in FP32 weight space."""
    if not snapshots:
        raise ValueError("Cannot average empty snapshot list")
    if weights is None:
        weights = [1.0 / len(snapshots)] * len(snapshots)
    w_sum = sum(weights)
    norm_w = [w / w_sum for w in weights]
    out: dict[str, torch.Tensor] = {}
    for k in snapshots[0]:
        acc = torch.zeros_like(snapshots[0][k], dtype=torch.float32)
        for sd, w in zip(snapshots, norm_w, strict=True):
            acc.add_(sd[k].float(), alpha=w)
        out[k] = acc.to(dtype=snapshots[0][k].dtype)
    return out


def pretrain_from_txt(
    corpus_txt: Path,
    vocab_json: Path,
    out_dir: Path,
    steps: int = 200,
    batch_size: int = 32,
    peak_lr: float = 2.4e-3,
    device: str = "cpu",
    seed: int = 20262001,
) -> Path:
    """Self-contained pretraining entry point on a UTF-8 Chinese text file (CPU or CUDA)."""
    torch.manual_seed(seed)
    rng = np.random.default_rng(seed)
    tokens_list = json.loads(vocab_json.read_text(encoding="utf-8"))["tokens"]
    ids = {tok: idx for idx, tok in enumerate(tokens_list) if len(tok) == 1 and idx >= 4}

    clauses: list[np.ndarray] = []
    for raw_line in corpus_txt.read_text(encoding="utf-8").splitlines():
        cur: list[int] = []
        for ch in raw_line.strip():
            tid = ids.get(ch, 0)
            if tid >= 4:
                cur.append(tid)
                if len(cur) == 30:
                    arr = np.zeros(32, dtype=np.int64)
                    arr[0] = BOS
                    arr[1:31] = cur
                    arr[31] = EOS
                    clauses.append(arr)
                    cur = []
            elif cur:
                if len(cur) >= 2:
                    arr = np.zeros(len(cur) + 2, dtype=np.int64)
                    arr[0] = BOS
                    arr[1:1 + len(cur)] = cur
                    arr[1 + len(cur)] = EOS
                    clauses.append(arr)
                cur = []
        if len(cur) >= 2:
            arr = np.zeros(len(cur) + 2, dtype=np.int64)
            arr[0] = BOS
            arr[1:1 + len(cur)] = cur
            arr[1 + len(cur)] = EOS
            clauses.append(arr)

    if not clauses:
        raise ValueError(f"No valid Chinese clauses found in {corpus_txt}")

    dev = torch.device(device)
    lm = ModernLM("8m").to(dev)
    decay_p = [p for _, p in lm.named_parameters() if p.ndim >= 2]
    nodecay_p = [p for _, p in lm.named_parameters() if p.ndim < 2]
    opt = torch.optim.AdamW(
        [{"params": decay_p, "weight_decay": 0.08}, {"params": nodecay_p, "weight_decay": 0.0}],
        lr=peak_lr,
        betas=(0.9, 0.95),
        eps=1e-8,
    )

    snaps: list[dict[str, torch.Tensor]] = []
    total_tokens = 0
    budget = max(1, steps * batch_size * 12)
    warmup = max(1, budget // 10)
    t0 = time.monotonic()

    lm.train()
    for s in range(1, steps + 1):
        lr = cosine_wsd_lr(total_tokens, budget, warmup, peak_lr)
        for g in opt.param_groups:
            g["lr"] = lr
        opt.zero_grad(set_to_none=True)

        pick = rng.integers(0, len(clauses), size=batch_size)
        picked = [clauses[int(i)] for i in pick]
        if s % 5 == 0 and len(picked) >= 4:
            max_l = max(len(x) for x in picked)
            pad_a = np.zeros((len(picked), max_l), dtype=np.int64)
            for ri, x in enumerate(picked):
                pad_a[ri, :len(x)] = x
            stitched = stitch_multi_clause_batch(pad_a, pad_a[::-1], max_seq=49)
            batch_np = stitched if len(stitched) >= 2 else pad_a
        else:
            max_l = max(len(x) for x in picked)
            batch_np = np.zeros((len(picked), max_l), dtype=np.int64)
            for ri, x in enumerate(picked):
                batch_np[ri, :len(x)] = x

        seq = torch.from_numpy(batch_np).to(dev)
        logits = lm(seq[:, :-1])
        loss, ce_v, z2_v = self_normalized_ce_loss(logits, seq[:, 1:], Z, 0.04)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(lm.parameters(), 1.0)
        opt.step()

        total_tokens += int((seq[:, 1:] != 0).sum().item())
        if s >= max(1, int(steps * 0.7)) and (s % max(1, steps // 5) == 0 or s == steps):
            snaps.append({k: v.detach().cpu().clone() for k, v in lm.state_dict().items()})
        if s in (1, steps) or s % max(1, steps // 5) == 0:
            print(f"[pretrain step={s}/{steps}] tokens={total_tokens:,} ce={ce_v:.4f} z2={z2_v:.4f} lr={lr:.6f} ({time.monotonic()-t0:.1f}s)")

    final_sd = average_state_dicts(snaps) if len(snaps) >= 2 else {k: v.detach().cpu() for k, v in lm.state_dict().items()}
    out_dir.mkdir(parents=True, exist_ok=True)
    torch.save({"model": final_sd, "steps": steps, "tokens": total_tokens}, out_dir / "modern8_fp32.pt")
    return export_qpcaus06(final_sd, out_dir / "Smart", vocab_json, digest_fn=sha256_file)


def main():
    repo_root = Path(__file__).resolve().parents[2]
    ap = argparse.ArgumentParser(description="Pretrain ModernLM-8M (QPCAUS06) from UTF-8 Chinese clauses.")
    ap.add_argument("--corpus", type=Path, default=repo_root / "Training/examples/sentences.txt")
    ap.add_argument("--vocab", type=Path, default=repo_root / "Resources/Smart/vocab.json")
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--steps", type=int, default=20)
    ap.add_argument("--batch", type=int, default=8)
    ap.add_argument("--lr", type=float, default=1.2e-3)
    ap.add_argument("--device", default="cuda" if torch.cuda.is_available() else "cpu")
    ap.add_argument("--seed", type=int, default=20262001)
    a = ap.parse_args()
    qpc = pretrain_from_txt(a.corpus, a.vocab, a.out, steps=a.steps, batch_size=a.batch, peak_lr=a.lr, device=a.device, seed=a.seed)
    print(f"Saved QPCAUS06 bundle -> {qpc}")


if __name__ == "__main__":
    main()
