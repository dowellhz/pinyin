"""Pretrain a private QingPin LM on filtered Chinese. Read only train/* and development rows."""
from __future__ import annotations
import argparse
import gzip
import json
import math
import time
from collections import Counter
from pathlib import Path

import numpy as np
import torch

if __package__:
    from .loss import ce_grad, selfcheck
    from .model import LM, Z, VOCAB, BOS, EOS
    from .training import Valid, vocabulary, digest, gpu_setup, dump, checkpoint, load_model
else:
    from loss import ce_grad, selfcheck
    from model import LM, Z, VOCAB, BOS, EOS
    from training import Valid, vocabulary, digest, gpu_setup, dump, checkpoint, load_model


class Clauses:
    """Randomly permute every row per source, bucket by length and reshuffle batches."""
    def __init__(self, name, seed, tokens, vocab, replay=None, cap=None):
        self.name = name
        self.rng = np.random.default_rng(seed)
        self.target = tokens
        self.vocab = vocab
        self.cap = cap
        self.shards = {}
        self.orders = []
        self.replay = replay or []
        self.schedule = []
        self.col = torch.arange(34, device="cuda", dtype=torch.int32)

    def read(self, stem, meta):
        path = Path("train")/(stem+".u16.gz")
        if digest(path) != meta["sha"] or meta["vocab"] != self.vocab or meta["source"] != self.name:
            raise ValueError("Bad input shard "+stem)
        with gzip.open(path,"rb") as f:
            a = np.frombuffer(f.read(), dtype="<u2")
        starts = np.flatnonzero(a==BOS).astype(np.int32)
        lengths = np.diff(starts, append=np.int32(len(a))) - 1
        if (len(starts) != meta["rows"] or lengths.sum() != meta["tokens"]
            or starts[0] or lengths.min()<5 or lengths.max()>33
            or not np.all(a[starts+lengths]==EOS) or a.max() >= VOCAB or a.min()<BOS):
            raise ValueError("Bad training sequences")
        # Gather straight from packed device memory, clear any values following EOS.
        device = torch.as_tensor(np.pad(a.view("<i2"), (0, 34)), device="cuda")
        groups = []
        for width in (8, 12, 16, 20, 24, 28, 32, 33):
            idx = np.flatnonzero((lengths > width-4 if width < 33 else lengths > 32) & (lengths <= width))
            if idx.size:
                groups.append((width, np.stack([starts[idx], lengths[idx]], axis=1)))
        return device, groups

    def epoch(self):
        epoch = len(self.orders)
        if epoch < len(self.replay):
            files = self.replay[epoch]
        else:
            files = {p.stem:json.loads(p.read_text()) for p in sorted(Path("train").glob(self.name+"*.json"))[:self.cap]}
        if not files:
            raise RuntimeError("No training data for "+self.name)
        self.orders.append(files)
        schedule = []
        for stem, meta in files.items():
            if stem not in self.shards:
                self.shards[stem] = self.read(stem, meta)
            device, groups = self.shards[stem]
            for width, table in groups:
                order = self.rng.permutation(len(table))
                size = (self.target//width//8)*8
                # One small tail batch per bucket is folded into the last full batch.
                batches = max(1, len(order)//size)
                for j in range(batches):
                    end = (j+1)*size if j+1<batches else len(order)
                    schedule.append((stem, width, table, order[j*size:end]))
        self.rng.shuffle(schedule)
        self.schedule = schedule
        print("data", self.name, epoch+1, len(files), len(schedule), sum(m["chars"] for m in files.values()), flush=True)

    def next(self, skip=False):
        if not self.schedule:
            self.epoch()
        stem, w, table, order = self.schedule.pop()
        offsets = table[order]
        n = int(offsets[:,1].sum())
        if skip:
            return None, n, len(order)
        rows = torch.as_tensor(offsets, device="cuda")
        col = self.col[:w+1]
        seq = self.shards[stem][0][rows[:,:1]+col].int().masked_fill_(col>rows[:,1:], 0)
        return seq, n, len(order)


def lr_for(tokens, args):
    if tokens < args.warmup:
        return args.lr*max(.03, tokens/args.warmup)
    f = min(1., (tokens-args.warmup) / (args.budget-args.warmup))
    return args.lr*(.06+.94*(.5+.5*math.cos(f*math.pi)))


def main(a):
    if not a.train:
        raise SystemExit("Use --train to start GPU work")
    if not (0<a.warmup<a.budget and a.batch>=4096 and 0<a.chat<1):
        raise ValueError("Check training budget and mixture")
    folder = Path("checkpoints")/a.run
    folder.mkdir(exist_ok=a.resume, parents=True)
    gpu_setup(a.seed)
    selfcheck()
    vocab = digest("vocab.json")
    ids = vocabulary()
    lm = load_model(a.extend, device="cuda") if a.extend else LM(a.size).cuda()
    if lm.size != a.size: raise ValueError("Cannot continue with a different size")
    parent = digest(a.extend) if a.extend else None
    print("model", sum(p.numel() for p in lm.parameters()), vars(a), flush=True)
    opt = torch.optim.AdamW([
        dict(params=[p for k,p in lm.named_parameters() if p.ndim>=2 and k!="pos.weight"], weight_decay=.08),
        dict(params=[p for k,p in lm.named_parameters() if p.ndim<2 or k=="pos.weight"], weight_decay=0.)],
        lr=a.lr, betas=(.9,.97), eps=1e-8, fused=True)
    dev = [Valid(file, ids) for file in ["valid.jsonl", "dev.jsonl"]]
    replay = json.loads(Path(a.schedule).read_text()) if a.schedule else {}
    start = best = step = total = 0
    if a.resume:
        state = checkpoint(folder/"progress.pt")
        prev = {"size":"8m","schedule":None,"extend":None,**state["args"],"resume":True}
        if state["vocab"]!=vocab or state.get("parent")!=parent or prev!=vars(a):
            raise RuntimeError("Cannot resume from different input")
        lm.load_state_dict(state["model"])
        opt.load_state_dict(state["opt"])
        for src, orders in state["orders"].items():
            replay[src] = orders+replay.get(src, [])[len(orders):]
        start, best = state["total"], state["best"]
        del state
    sources=("chat","web","talk","more") if a.extend else ("chat","web")
    loaders = {s:Clauses(s, a.seed+i+1, a.batch, vocab, replay.get(s), a.max_web if s=="web" else None)
               for i,s in enumerate(sources)}
    rng = np.random.default_rng(a.seed)
    seen = Counter()
    chars = Counter()
    stat = torch.zeros(3, device="cuda")
    def consume(skip):
        x=rng.random()
        if a.extend:
            # Replay a minority of the first two sources, retain new dialogue
            # diversity and train mostly on the additional Mandarin web shard.
            src="chat" if x<.13 else "web" if x<.19 else "talk" if x<.31 else "more"
        else:
            src = "chat" if x<a.chat else "web"
        seq, n, rows = loaders[src].next(skip)
        seen[src] += n
        chars[src] += n-rows
        return seq,n
    while total<start:
        _, n = consume(True)
        total += n
        step += 1
    if total != start:
        raise RuntimeError("Resume failed")
    for loader in loaders.values():
        if not loader.schedule:
            loader.epoch()
    next_check = (total//a.every+1)*a.every
    begin = t = time.monotonic()
    last = start
    lm.train()
    while total < a.budget:
        seq,n = consume(False)
        rate = lr_for(total, a)
        for g in opt.param_groups:
            g["lr"] = rate
        opt.zero_grad(set_to_none=True)
        with torch.autocast("cuda", dtype=torch.bfloat16):
            logits = lm(seq[:,:-1])
        grad, parts = ce_grad(logits, seq[:,1:], n, Z, a.z)
        logits.backward(grad)
        del logits, grad
        norm = torch.nn.utils.clip_grad_norm_(lm.parameters(), 1., foreach=True)
        opt.step()
        stat[:2] += parts
        stat[2] += norm*n
        total += n
        step += 1
        check = total>=next_check or total>=a.budget
        if step in [1, 10, 50] or step%500==0 or check:
            ce, z2, gnorm = (stat/(total-last)).tolist()
            if not math.isfinite(ce+z2+gnorm):
                raise FloatingPointError("Nonfinite loss")
            now = time.monotonic()
            speed = (total-last)/(now-t)
            print(f"step {step} tokens {total} CE {ce:.4f} z {z2**.5:.3f} grad {gnorm:.3f} "
                  f"lr {rate:.6f} speed {speed/1e3:.1f}k/s elapsed {now-begin:.1f}s", flush=True)
            t = now
            last = total
            stat.zero_()
        if check:
            results = [v.evaluate(lm) for v in dev]
            row = dict(step=step, tokens=dict(seen), chars=dict(chars), total=total, lr=rate, scores=results)
            print(json.dumps(row), flush=True)
            with (folder/"valid.jsonl").open("a") as f:
                print(json.dumps(row), file=f)
            state = dict(model=lm.state_dict(), vocab=vocab, args=vars(a), parent=parent, **row)
            dump(folder/f"lm-{total//1000000}m.pt", state)
            value = results[0][0]+results[1][0]
            if value>best:
                best=value
                dump(folder/"best.pt", state)
            dump(folder/"progress.pt", dict(**state, opt=opt.state_dict(), best=best,
                 orders={s:l.orders for s,l in loaders.items()}))
            next_check += a.every
            lm.train()
            t = time.monotonic()
    if a.schedule and any(l.orders != replay[s] for s,l in loaders.items()):
        raise RuntimeError("Schedule did not match")
    (folder/"schedule.json").write_text(json.dumps({s:l.orders for s,l in loaders.items()}))
    print("finished", total, "peak bytes", torch.cuda.max_memory_allocated(), flush=True)


if __name__=="__main__":
    p = argparse.ArgumentParser(allow_abbrev=False)
    p.add_argument("--train", action="store_true")
    p.add_argument("--resume", action="store_true")
    p.add_argument("--run", default="base")
    p.add_argument("--size", choices=["8m","16m"], default="8m")
    p.add_argument("--schedule", help="Reuse exactly the same per-epoch input file manifest")
    p.add_argument("--extend",help="Continue the same width using the additional filtered training sources")
    p.add_argument("--seed", type=int, default=917405)
    p.add_argument("--lr", type=float, default=.0016)
    p.add_argument("--budget", type=int, default=1350000000)
    p.add_argument("--warmup", type=int, default=20000000)
    p.add_argument("--every", type=int, default=75000000)
    p.add_argument("--batch", type=int, default=12288)
    p.add_argument("--max-web", type=int)
    p.add_argument("--z", type=float, default=.04)
    p.add_argument("--chat", type=float, default=.34)
    main(p.parse_args())
