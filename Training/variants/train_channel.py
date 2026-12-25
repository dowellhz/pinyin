"""Train only on labelled LCCC variants plus their clean controls, in a fresh directory."""
import argparse
from collections import Counter
import json
import math
from pathlib import Path
import time

import numpy as np
from safetensors.torch import save_file
import torch
import torch.nn.functional as F

from channel import (CATEGORIES, PADDING, Channel, digest, edit_label, examples,
                     expansion_labels, letters, read_channel)
from solo.training import gpu_setup


def encode(rows, syllables, device):
    ids = {s: i + 1 for i, s in enumerate(syllables)}
    width = max(max(len(r["keys"]), len(r["clean"])) for r in rows) + 1
    n = len(rows) * 2
    keys = np.zeros((n, width), dtype=np.int32)
    types = np.zeros(n, dtype=np.int64)
    edits = np.full(n, PADDING, dtype=np.int64)
    expansions = np.full((n, width), PADDING, dtype=np.int64)
    for i, row in enumerate(rows):
        for j, field in ((i, "keys"), (i + len(rows), "clean")):
            seq = letters(row[field])
            keys[j, :len(seq)] = seq
        types[i] = CATEGORIES.index(row["category"])
        if types[i] in (1, 2):
            labels = expansion_labels(row, ids)
            expansions[i, :len(labels)] = labels
        elif types[i] in (3, 4):
            edits[i] = edit_label(row)
        else:
            raise ValueError("Unlabelled variant")
    return tuple(torch.from_numpy(arr).to(device) for arr in (keys, types, edits, expansions))


def masked_ce(logits, labels):
    loss = F.cross_entropy(logits, labels, ignore_index=PADDING, reduction="sum")
    return loss / labels.ne(PADDING).sum().clamp(min=1)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--input", type=Path, default=Path("."))
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--epochs", type=int, default=16)
    p.add_argument("--batch", type=int, default=512)
    p.add_argument("--seed", type=int, default=20261226)
    p.add_argument("--train", action="store_true")
    a = p.parse_args()
    if not a.train or a.epochs < 1 or not 32 <= a.batch <= 1024:
        p.error("Pass --train and a valid schedule to start CUDA training")
    rows, manifest = examples(a.input)
    syllables = sorted({s for r in rows for s in r["syllables"]})
    gpu_setup(a.seed)
    a.out.mkdir(exist_ok=False)
    model = Channel(syllables).cuda()
    params = sum(t.numel() for t in model.parameters())
    if params + 7_905_280 > 8_000_000:
        raise ValueError("Combined parameter budget exceeded")
    x, y, op, abbr = encode(rows, syllables, "cuda")
    # Pad only to the largest input in each randomly bucketed batch.
    sizes = x.ne(0).sum(1).cpu()
    n = len(x)
    buckets = [(sizes > k) & (sizes <= k + 8) for k in range(0, x.shape[1], 8)]
    indexes = [torch.where(mask)[0] for mask in buckets if mask.any()]
    steps = a.epochs * sum(math.ceil(len(z) / a.batch) for z in indexes)
    optim = torch.optim.AdamW(model.parameters(), lr=0.0025, betas=(0.9, 0.98), weight_decay=0.025, fused=True)
    schedule = torch.optim.lr_scheduler.OneCycleLR(optim, 0.0025, total_steps=steps, pct_start=0.08,
                                                    anneal_strategy="cos", cycle_momentum=False)
    info = dict(rows=len(rows), categories=dict(Counter(r["category"] for r in rows)),
                clean_controls=len(rows), source=manifest["output"], parameters=params,
                total_with_lm=params + 7_905_280, syllables=len(syllables), seed=a.seed, steps=steps,
                epochs=a.epochs, batch=a.batch, torch=torch.__version__, device=torch.cuda.get_device_name(),
                files={name: digest(Path(__file__).with_name(name)) for name in ("channel.py", "train_channel.py")})
    print(json.dumps(info), flush=True)
    (a.out / "run.json").write_text(json.dumps(info, indent=2) + "\n")
    for epoch in range(1, a.epochs + 1):
        start = time.monotonic()
        batches = []
        for z in indexes:
            perm = z[torch.randperm(len(z))]
            width = int(sizes[z].max())
            batches.extend((width, t) for t in perm.split(a.batch))
        totals = torch.zeros(7, device="cuda", dtype=torch.float64)
        model.train()
        for j in torch.randperm(len(batches)).tolist():
            width, batch = batches[j]
            idx = batch.cuda()
            k, e, s = y[idx], op[idx], abbr[idx, :width].flatten()
            optim.zero_grad(set_to_none=True)
            with torch.autocast("cuda", dtype=torch.bfloat16):
                kind, edit, expansion = model(x[idx, :width])
                expansion = expansion.flatten(0, 1)
                mode_loss = F.cross_entropy(kind, k)
                repair_loss = masked_ce(edit, e)
                expand_loss = masked_ce(expansion, s)
                loss = mode_loss + repair_loss + 0.75 * expand_loss
            loss.backward()
            torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0, foreach=True)
            optim.step()
            schedule.step()
            with torch.no_grad():
                totals[0] += len(batch)
                totals[1] += loss * len(batch)
                totals[2] += (kind.argmax(1) == k).sum()
                totals[3] += (edit.argmax(1) == e).sum()
                totals[4] += (e != PADDING).sum()
                totals[5] += (expansion.argmax(1) == s).sum()
                totals[6] += (s != PADDING).sum()
        cnt, value, correct, repaired, edits, expanded, positions = totals.tolist()
        if cnt != n or edits != len(rows) // 2 or not math.isfinite(value):
            raise ValueError("Incomplete epoch or nonfinite loss")
        stats = dict(epoch=epoch, seen=int(cnt), loss=value/cnt, kind=correct/cnt, action=repaired/edits,
                     expansion=expanded/positions, seconds=round(time.monotonic() - start, 2))
        if epoch in (4, 8, a.epochs):
            file = a.out / f"channel-{epoch}.safetensors"
            meta = dict(format="qp-channel-v1", syllables=json.dumps(syllables), source=manifest["output"])
            save_file({k: v.detach().cpu().half() for k, v in model.state_dict().items()}, str(file), metadata=meta)
            verify = read_channel(file)
            if any(not torch.isfinite(t).all() for t in verify.parameters()):
                raise ValueError("Invalid serialized weights")
            stats.update(sha256=digest(file), bytes=file.stat().st_size)
        with (a.out / "train.jsonl").open("a") as out:
            print(json.dumps(stats), file=out)
        print(json.dumps(stats), flush=True)


if __name__ == "__main__":
    main()
