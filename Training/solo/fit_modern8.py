"""`<eos>`-Verified Candidate-Tree Contrastive Ranking & Bidirectional Orthography Training (`fit_modern8.py`)
for `ModernLM-8M` (`QPCAUS06`).

Core design:
  1. Candidate-tree shared-prefix scoring with `<eos>` completeness verification (`eos_ok`):
       - All candidate groups supervise per-character average score `sc_char = char_sum / L` + `Z = 12.0` self-normalization.
       - Verified complete phrase/clause groups (`eos_ok == True`) simultaneously supervise runtime `<eos>` score:
           `sc_eos = (char_sum + 0.30 * eos_val) / (L + 0.30)`,
         preventing truncated spans from corrupting the `<eos>` head while teaching complete-word termination.
  2. Length-calibrated contrastive logits (`logits = sc * L_avg^0.85`) + KL / MSE drift anchor to the pretrained reference model.
  3. Bidirectional proofread orthography confusion contrast (`的/地/得`, `在/再`, `那/哪`, `做/作`, `象/像`, `戴/带`, `账/帐`).
"""
from __future__ import annotations
import argparse
import copy
import json
from pathlib import Path
import numpy as np
import torch
import torch.nn.functional as F

from .modern_model import ModernLM, BOS, EOS, EOS_BETA, MODERN_MAX_CTX, Z, export_qpcaus06, sha256_file

DANGLING_END_CHARS = frozenset("的了着过和与及或把被让给向往从在当比跟同对将但而却虽因由于")

ORTHO_CONFUSION_GROUPS = (
    ("的", "地", "得"),
    ("在", "再"),
    ("那", "哪"),
    ("做", "作"),
    ("象", "像"),
    ("戴", "带"),
    ("账", "帐"),
    ("须", "需"),
    ("已", "以"),
)


def score_group_char_and_eos(
    lm: ModernLM,
    context: str,
    choices: list[str],
    vocab_ids: dict[str, int],
    eos_beta: float = EOS_BETA,
) -> tuple[torch.Tensor, torch.Tensor, torch.Tensor, float]:
    """Differentiable `<eos>`-aware candidate group scorer returning `(sc_char, sc_eos, z_penalty, avg_len)`."""
    dev = lm.emb.weight.device
    ctx_toks = [BOS] + [vocab_ids.get(c, 1) for c in context[-MODERN_MAX_CTX:]]
    c_len = len(ctx_toks)
    seqs = []
    w_lens = []
    for ch_word in choices:
        w_ids = [vocab_ids[c] for c in ch_word]
        seqs.append(ctx_toks + w_ids)
        w_lens.append(len(w_ids))
    max_len = max(len(s) for s in seqs)
    inp = torch.zeros((len(seqs), max_len), dtype=torch.long, device=dev)
    for i, s in enumerate(seqs):
        inp[i, :len(s)] = torch.tensor(s, dtype=torch.long, device=dev)

    h = lm.hidden(inp)
    sc_char_list = []
    sc_eos_list = []
    z_terms = []
    for i, wl in enumerate(w_lens):
        w_tok = inp[i, c_len:c_len + wl]
        h_prev = h[i, c_len - 1:c_len - 1 + wl]
        c_vals = (h_prev * lm.emb(w_tok)).sum(-1) + lm.bias[w_tok] - Z
        c_sum = c_vals.sum()
        sc_char_list.append(c_sum / float(max(1, wl)))

        h_last = h[i, c_len + wl - 1]
        eos_val = (h_last * lm.emb.weight[EOS]).sum() + lm.bias[EOS] - Z
        sc_eos_list.append((c_sum + eos_beta * eos_val) / (float(wl) + eos_beta))

        full_logits = F.linear(h[i, c_len - 1:c_len + wl], lm.emb.weight, lm.bias)
        z_terms.append((torch.logsumexp(full_logits.float(), dim=-1) - Z).square().mean())

    avg_len = sum(w_lens) / float(len(w_lens))
    return torch.stack(sc_char_list), torch.stack(sc_eos_list), torch.stack(z_terms).mean(), avg_len


def is_eos_complete_group(
    eos_ref_lm: ModernLM,
    context: str,
    choices: list[str],
    target_idx: int,
    vocab_ids: dict[str, int],
) -> bool:
    """Verify whether the gold target in `choices[target_idx]` is a complete utterance suitable for `<eos>` supervision."""
    gold = choices[target_idx]
    if context and len(gold) >= 3 and gold[-1] in DANGLING_END_CHARS:
        return False
    with torch.no_grad():
        dev = eos_ref_lm.emb.weight.device
        ctx_toks = [BOS] + [vocab_ids.get(c, 1) for c in context[-MODERN_MAX_CTX:]]
        c_len = len(ctx_toks)
        eos_vals = []
        for w in choices:
            seq = torch.tensor([ctx_toks + [vocab_ids[c] for c in w]], dtype=torch.long, device=dev)
            h = eos_ref_lm.hidden(seq)
            h_last = h[0, c_len + len(w) - 1]
            ev = float(((h_last * eos_ref_lm.emb.weight[EOS]).sum() + eos_ref_lm.bias[EOS] - Z).item())
            eos_vals.append(ev)
        gold_eos = eos_vals[target_idx]
        rivals = [v for idx, v in enumerate(eos_vals) if idx != target_idx]
        max_rival = max(rivals) if rivals else gold_eos
        return gold_eos >= -2.55 and (max_rival - gold_eos) <= 0.35


def build_ortho_pairs_from_clause(clause: str, vocab_ids: dict[str, int], max_groups: int = 2) -> list[dict]:
    """Generate bidirectional proofread orthography confusion groups (`的/地/得`, `在/再`, `做/作`, etc.) from a clean clause."""
    char_to_group = {}
    for grp in ORTHO_CONFUSION_GROUPS:
        if all(ch in vocab_ids for ch in grp):
            for ch in grp:
                char_to_group[ch] = grp
    out = []
    if len(clause) < 3 or any(c not in vocab_ids for c in clause):
        return out
    for idx, ch in enumerate(clause):
        if ch not in char_to_group:
            continue
        grp = char_to_group[ch]
        choices = [clause[:idx] + alt + clause[idx + 1:] for alt in grp]
        out.append({"context": "", "choices": choices, "target": clause})
        if len(out) >= max_groups:
            break
    return out


def hybrid_contrastive_rank_loss(
    lm: ModernLM,
    anchor: ModernLM,
    context: str,
    choices: list[str],
    target_idx: int,
    eos_ok: bool,
    vocab_ids: dict[str, int],
    kl_w: float = 0.35,
    keep_w: float = 0.08,
    temp: float = 1.5,
) -> torch.Tensor:
    """Compute `<eos>`-gated length-scaled contrastive ranking loss with KL & MSE drift anchor."""
    sc_c, sc_e, z_pen, avg_len = score_group_char_and_eos(lm, context, choices, vocab_ids)
    with torch.no_grad():
        t_c, t_e, _, _ = score_group_char_and_eos(anchor, context, choices, vocab_ids)

    fac = float(avg_len) ** 0.85
    y = torch.tensor(target_idx, dtype=torch.long, device=sc_c.device)
    logits_c = (sc_c * fac).float()
    t_logits_c = (t_c * fac).float()

    loss_c = F.cross_entropy(logits_c.unsqueeze(0), y.unsqueeze(0))
    kl_c = (temp * temp) * F.kl_div(
        F.log_softmax((logits_c / temp).unsqueeze(0), dim=-1),
        F.softmax((t_logits_c / temp).unsqueeze(0), dim=-1),
        reduction="batchmean",
    )

    if eos_ok:
        logits_e = (sc_e * fac).float()
        t_logits_e = (t_e * fac).float()
        loss_e = F.cross_entropy(logits_e.unsqueeze(0), y.unsqueeze(0))
        kl_e = (temp * temp) * F.kl_div(
            F.log_softmax((logits_e / temp).unsqueeze(0), dim=-1),
            F.softmax((t_logits_e / temp).unsqueeze(0), dim=-1),
            reduction="batchmean",
        )
        loss_ce = 0.35 * loss_c + 0.65 * loss_e
        loss_kl = 0.45 * kl_c + 0.55 * kl_e
    else:
        loss_ce = loss_c
        loss_kl = kl_c

    diff_sq = (sc_c.float() - t_c.float()).square().mean()
    return loss_ce + kl_w * loss_kl + keep_w * diff_sq + 0.12 * z_pen


def fit_ranking_jsonl(
    weights_pt: Path | None,
    rank_jsonl: Path,
    vocab_json: Path,
    out_dir: Path,
    steps: int = 30,
    lr: float = 3.0e-5,
    device: str = "cpu",
    seed: int = 20262300,
) -> Path:
    torch.manual_seed(seed)
    tokens_list = json.loads(vocab_json.read_text(encoding="utf-8"))["tokens"]
    vocab_ids = {tok: idx for idx, tok in enumerate(tokens_list) if len(tok) == 1 and idx >= 4}

    groups = []
    for line in rank_jsonl.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        obj = json.loads(line)
        ctx = obj.get("context", "") or ""
        choices = obj["choices"]
        tgt = obj["target"]
        if tgt in choices and len(choices) >= 2 and all(all(c in vocab_ids for c in w) for w in choices):
            groups.append((ctx, choices, choices.index(tgt)))
    if not groups:
        raise ValueError(f"No valid ranking groups in {rank_jsonl}")

    dev = torch.device(device)
    lm = ModernLM("8m").to(dev)
    if weights_pt and weights_pt.is_file():
        st = torch.load(weights_pt, map_location=dev, weights_only=False)
        sd = st["model"] if isinstance(st, dict) and "model" in st else st
        lm.load_state_dict(sd, strict=True)

    anchor = copy.deepcopy(lm).eval().requires_grad_(False)
    eos_flags = [is_eos_complete_group(anchor, ctx, ch, ti, vocab_ids) for ctx, ch, ti in groups]

    opt = torch.optim.AdamW(lm.parameters(), lr=lr, betas=(0.9, 0.98), weight_decay=0.01)
    lm.train()
    for s in range(1, steps + 1):
        opt.zero_grad(set_to_none=True)
        ctx, ch, ti = groups[(s - 1) % len(groups)]
        eok = eos_flags[(s - 1) % len(groups)]
        loss = hybrid_contrastive_rank_loss(lm, anchor, ctx, ch, ti, eok, vocab_ids)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(lm.parameters(), 1.0)
        opt.step()

    out_dir.mkdir(parents=True, exist_ok=True)
    final_sd = {k: v.detach().cpu() for k, v in lm.state_dict().items()}
    torch.save({"model": final_sd, "steps": steps}, out_dir / "modern8_fit_fp32.pt")
    return export_qpcaus06(final_sd, out_dir / "Smart", vocab_json, digest_fn=sha256_file)


def main():
    repo_root = Path(__file__).resolve().parents[2]
    ap = argparse.ArgumentParser(description="Contrastive candidate-tree ranking trainer for ModernLM-8M.")
    ap.add_argument("--weights", type=Path, default=None)
    ap.add_argument("--rank", type=Path, default=repo_root / "Training/examples/ranking.jsonl")
    ap.add_argument("--vocab", type=Path, default=repo_root / "Resources/Smart/vocab.json")
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--steps", type=int, default=20)
    ap.add_argument("--lr", type=float, default=3.0e-5)
    ap.add_argument("--device", default="cuda" if torch.cuda.is_available() else "cpu")
    a = ap.parse_args()
    qpc = fit_ranking_jsonl(a.weights, a.rank, a.vocab, a.out, steps=a.steps, lr=a.lr, device=a.device)
    print(f"Saved QPCAUS06 bundle -> {qpc}")


if __name__ == "__main__":
    main()
