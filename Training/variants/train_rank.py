"""Fine-tune the existing 8M LM on public-lexicon alternatives plus the observed text."""
import argparse
import copy
import json
import math
from pathlib import Path
import time

import numpy as np
from safetensors.torch import save_file
import torch
import torch.nn.functional as F

from channel import digest, examples
from solo.model import BOS, Z
from solo.training import gpu_setup, load_model, vocabulary


def load_data(root, vocab):
    rows, manifest = examples(root)
    ids = vocabulary(vocab)
    with np.load(root / "choices.npz", allow_pickle=False) as f:
        if f["source"].item() != manifest["output"] or f["vocabulary"].item() != digest(vocab):
            raise ValueError("Wrong spelling set or vocabulary")
        data = f["alternatives"].astype(np.int32)
    if data.shape != (len(rows), 6, 8) or data.min() < 0 or data.max() >= len(ids):
        raise ValueError("Unexpected candidate bank")
    for i, row in enumerate(rows):
        gold = [ids[c] for c in row["target"]]
        if not np.array_equal(data[i, 0], gold + [0] * (8 - len(gold))):
            raise ValueError("Candidate order mismatch")
    # A slot must be either a same-length complete sentence or empty.
    mask = data != 0
    if np.any(mask != (mask[:, :, :1] & mask[:, :1, :])):
        raise ValueError("Mismatched candidate lengths")
    return torch.from_numpy(data), manifest["output"]


def scores(model, labels):
    # Training query is candidate Hanzi only, identical to the native LM.
    batch, k, n = labels.shape
    ids = labels.flatten(0, 1)
    source = F.pad(ids[:, :-1], (1, 0), value=BOS)
    h = model.hidden(source).view(batch, k, n, -1)
    per_token = (h * model.emb(labels)).sum(-1) + model.bias[labels.long()] - Z
    count = labels.ne(0).sum(-1)
    score = (per_token * labels.ne(0)).sum(-1) / count.clamp(min=1)
    return score, h[:, 0], count


def objective(model, parent, batch):
    with torch.no_grad():
        anchor, _, _ = scores(parent, batch)
    pred, h, count = scores(model, batch)
    width = count.float().pow(0.85)
    logits = (pred * width).masked_fill(count == 0, -1e4)
    teacher = (anchor * width).masked_fill(count == 0, -1e4)
    rank = -F.log_softmax(logits, 1)[:, 0].mean()
    # Keep general language quality and the absolute calibration required
    # by the Mac's fixed thresholds. No external teacher or held-out labels.
    keep = ((anchor - pred).square() * count).sum() / count.ne(0).sum()
    kl = F.kl_div(F.log_softmax(logits, 1), F.softmax(teacher, 1), reduction="batchmean")
    target = batch[:, 0]
    valid = target.ne(0)
    full = F.linear(h[valid], model.emb.weight, model.bias).float()
    lm = F.cross_entropy(full, target[valid].long())
    norm = (torch.logsumexp(full, -1) - Z).square().mean()
    return rank + 0.16 * keep + 0.3 * kl + 0.20 * (lm + 0.04 * norm), (rank, keep, kl, lm, norm)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--input", type=Path, default=Path("."))
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--epochs", type=int, default=3)
    p.add_argument("--batch", type=int, default=256)
    p.add_argument("--seed", type=int, default=58202)
    p.add_argument("--lr", type=float, default=2e-5)
    p.add_argument("--train", action="store_true")
    a = p.parse_args()
    if not a.train or not 1 <= a.epochs <= 20 or not 32 <= a.batch <= 512 or not 0 < a.lr <= 0.0001:
        p.error("Pass --train with a valid schedule")
    vocab = a.input / "vocab.json"
    base = a.input / "qingpin-8m.safetensors"
    data, source = load_data(a.input, vocab)
    model = load_model(base, vocab)
    gpu_setup(a.seed)
    a.out.mkdir(exist_ok=False)
    model = model.cuda().train()
    parent = copy.deepcopy(model).eval().requires_grad_(False)
    data = data.cuda()
    info = dict(train=source, candidates=digest(a.input / "choices.npz"), base=digest(base),
                program=digest(Path(__file__)), parameters=sum(p.numel() for p in model.parameters()),
                rows=len(data), with_negative=data[:, 1, 0].ne(0).sum().item(),
                seed=a.seed, epochs=a.epochs, batch=a.batch, lr=a.lr, torch=torch.__version__,
                device=torch.cuda.get_device_name())
    print(json.dumps(info), flush=True)
    (a.out / "run.json").write_text(json.dumps(info, indent=2) + "\n")
    opt = torch.optim.AdamW(model.parameters(), lr=a.lr, betas=(0.9, 0.98), weight_decay=.02, fused=True)
    steps = math.ceil(len(data) / a.batch) * a.epochs
    schedule = torch.optim.lr_scheduler.OneCycleLR(opt, a.lr, total_steps=steps, cycle_momentum=False,
                                                    pct_start=0.1, anneal_strategy="cos")
    for epoch in range(1, a.epochs + 1):
        start = time.monotonic()
        totals = torch.zeros(6, device="cuda", dtype=torch.float64)
        n = 0
        for order in torch.randperm(len(data), device="cuda").split(a.batch):
            opt.zero_grad(set_to_none=True)
            with torch.autocast("cuda", dtype=torch.bfloat16):
                loss, parts = objective(model, parent, data[order])
            loss.backward()
            torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0, foreach=True)
            opt.step()
            schedule.step()
            with torch.no_grad():
                totals += torch.stack([loss, *parts]) * len(order)
            n += len(order)
        if not torch.isfinite(totals).all() or n != len(data):
            raise ValueError("Incomplete epoch or invalid loss")
        dst = a.out / f"rank-{epoch}.safetensors"
        save_file({k: v.detach().cpu() for k, v in model.state_dict().items()}, str(dst),
                  metadata={"qingpin_8m_vocab_sha256": digest(vocab)})
        load_model(dst, vocab)
        entry = dict(epoch=epoch, seen=n, seconds=round(time.monotonic() - start, 2), sha256=digest(dst),
                     **dict(zip(("loss", "rank", "keep", "kl", "lm", "norm"), (totals/n).tolist())))
        print(json.dumps(entry), flush=True)
        with (a.out / "train.jsonl").open("a") as f:
            print(json.dumps(entry), file=f)


if __name__ == "__main__":
    main()
