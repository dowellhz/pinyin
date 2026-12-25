"""Teach one existing 8M network how a clause can continue after punctuation.

Only post-separator Han characters contribute language loss. The marker-only
control updates precisely one row of the tied embedding. Neither configuration
changes the inference graph, vocabulary or context length.
"""
from __future__ import annotations
import argparse
import copy
import gzip
import hashlib
import json
import math
from pathlib import Path
import time

import numpy as np
import torch
import torch.nn.functional as F

if __package__:
    from .model import Z
    from .training import Valid, digest, dump, gpu_setup, load_model, vocabulary
else:
    from model import Z
    from training import Valid, digest, dump, gpu_setup, load_model, vocabulary

ROWS = 524288
WIDTH = 32


def validate(u):
    if u.ndim != 2 or u.shape[1] != WIDTH or len(u)==0 or u.dtype != np.dtype("<u2"):
        raise ValueError("Wrong shape or dtype")
    if not np.all(u[:,0]==2) or not np.all((u==1).sum(1)==1):
        raise ValueError("Bad start or number of separators")
    marker = (u==1).argmax(1)
    end = (u!=0).sum(1)
    if np.any(marker<3) or np.any(marker>20) or np.any(end-marker<3) or u.max()>=12288:
        raise ValueError("Invalid boundary index")
    j = np.arange(WIDTH)[None,:]
    chars = (j!=0) & (j<end[:,None]) & (j!=marker[:,None])
    if not np.array_equal(u>=4,chars):
        raise ValueError("Unexpected token or padding")
    return int((marker-1).sum()), int((end-marker-1).sum())


def load(source, ver, root=Path("train")):
    path = root/(source+".u16.gz")
    meta = json.loads((root/(source+".json")).read_text())
    if digest(path)!=meta["sha"] or meta["vocab"]!=ver:
        raise ValueError("Source hash mismatch")
    with gzip.open(path, "rb") as f:
        data = np.frombuffer(f.read(2*ROWS*WIDTH+1),"<u2").reshape(ROWS,WIDTH)
    a,b = validate(data)
    if a!=meta["counts"]["before"] or b!=meta["counts"]["after"]:
        raise ValueError("Bad position count")
    return data, meta


def train_batch(model, batch, marker_only, z, weight=1.):
    if __package__:
        from .loss import ce_grad
    else:
        from loss import ce_grad
    x, y = batch[:,:-1], batch[:,1:]
    # A target can be seen only by its successors. One symbol denotes the boundary.
    mask = (x.eq(1).cumsum(1)>0) & (y>=4)
    with torch.autocast("cuda",dtype=torch.bfloat16):
        states = model.hidden(x)
        full = F.linear(states[mask], model.emb.weight, model.bias)
    labels = y[mask]
    count = labels.numel()
    if not count:
        raise ValueError("Empty supervision")
    grad,stats = ce_grad(full,labels,count,Z,z)
    full.backward(grad if weight == 1. else grad*weight)
    if marker_only:
        e = model.emb.weight.grad
        e[0].zero_()
        e[2:].zero_()
    return stats, count


def rehearsal(model, anchor, a, proof, order):
    """Mix the earlier candidate objective back in to protect ordinary input."""
    if __package__:
        from .branch import load_shard, make_tree, plan
        from .fit import objective
    else:
        from branch import load_shard, make_tree, plan
        from fit import objective
    for i, shard in enumerate(a.replay):
        data, signature = load_shard(shard)
        proof["inputs"][f"p{shard:02}"] = signature
        whole = torch.from_numpy(data).to("cuda")
        for rows, n, width in plan(data, a.replay_batch, a.seed+i, order):
            batch = whole[rows]
            with torch.autocast("cuda", dtype=torch.bfloat16):
                loss = objective(model, anchor, make_tree(batch, n, width), batch[:, 0].long(), a)
            loss.backward()
            yield len(batch), loss.detach()
        del whole, data


def evaluation(model, dev):
    results = {k:s.evaluate(model,amp=False)[0] for k,s in dev.items()}
    ratios = {k:n/len(dev[k].labels) for k,n in results.items()}
    clean = sum(ratios[k] for k in ("valid","dev","strict-dev"))/3
    value = .65*clean + .35*ratios["edge"]
    return results, value, clean


def main(a):
    if not a.train or not 0<a.lr<.1 or a.batch<8 or a.steps<1 or a.warmup<1 or a.every<1:
        raise SystemExit("Invalid GPU training request")
    if a.batch % 2 or ROWS%(a.batch//2):
        raise ValueError("Need equal-size dialogue and web minibatches")
    if a.replay and (a.mode != "all" or not 0 < a.edge_weight <= 1 or a.replay_batch < 8
                     or min(a.kl, a.keep) < 0):
        raise ValueError("Invalid candidate rehearsal")
    if a.steps * a.batch > len(a.parts) * 2 * ROWS:
        raise ValueError("Not enough training rows")
    folder=Path("checkpoints")/a.run
    folder.mkdir(parents=True,exist_ok=False)
    gpu_setup(a.seed)
    ids = vocabulary()
    ver = digest("vocab.json")
    model = load_model(a.source,device="cuda")
    if model.size!="8m":
        raise ValueError("Only 8M models supported")
    a.size=model.size
    dev = {k:Valid(k+".jsonl",ids) for k in ["valid","dev","strict-dev"]}
    dev["edge"]=Valid(a.dev,ids)
    before,initial,clean = evaluation(model,dev)
    best = -1.
    if a.mode=="marker":
        model.requires_grad_(False)
        model.emb.weight.requires_grad_(True)
        orig = model.emb.weight.detach().clone()
    params = [x for x in model.parameters() if x.requires_grad]
    opt = torch.optim.AdamW(params,lr=a.lr,betas=(.9,.98),eps=1e-8,weight_decay=0.,fused=True)
    proof = dict(source=digest(a.source),vocab=ver,args=vars(a),initial=before,initial_clean=clean,
                 initial_quality=initial,inputs={},dev_sha=digest(a.dev))
    print("start",proof,flush=True)
    t = time.monotonic()
    steps = rows = tokens = 0
    stat = torch.zeros(3,device="cuda")
    best_step = 0
    rng = np.random.default_rng(a.seed)
    order = hashlib.sha256()
    regular = None
    if a.replay:
        a.power, a.scale, a.temperature, a.lm = .85, 1., 1.5, 0.
        anchor = copy.deepcopy(model).eval().requires_grad_(False)
        regular = rehearsal(model, anchor, a, proof, order)
        proof["regular"] = 0
    replay_loss = torch.zeros((), device="cuda")
    logged_steps = 0
    half = a.batch//2
    total = 0
    for num in a.parts:
        groups=[]
        perms=[]
        for prefix in ("chat","web"):
            name=f"edge-{prefix}-{num:02}"
            raw, info=load(name,ver)
            proof["inputs"][name]=info["sha"]
            groups.append(torch.from_numpy(raw.astype(np.int32)).to("cuda"))
            perm = rng.permutation(ROWS)
            order.update(perm.astype("<i4").tobytes())
            perms.append(torch.from_numpy(perm).to("cuda"))
        model.train()
        for i in range(0,ROWS,half):
            steps += 1
            rate = a.lr*min(1.,steps/a.warmup)*(.55+.45*math.cos(math.pi*steps/a.steps))
            opt.param_groups[0]["lr"]=rate
            batch=torch.cat([block[p[i:i+half]] for block,p in zip(groups,perms)])
            opt.zero_grad(set_to_none=True)
            parts,n=train_batch(model,batch,a.mode=="marker",a.z,a.edge_weight if regular else 1.)
            if regular:
                result = next(regular, None)
                if result is None:
                    raise ValueError("Insufficient rehearsal records")
                proof["regular"] += result[0]
                replay_loss += result[1]
                logged_steps += 1
            norm=torch.nn.utils.clip_grad_norm_(params,1.,foreach=True)
            if not torch.isfinite(norm):
                raise FloatingPointError("Nonfinite gradient")
            opt.step()
            stat[:2]+=parts
            stat[2]+=norm*n
            total+=n
            rows+=len(batch)
            tokens+=n
            if steps in (1,25) or steps%200==0 or steps==a.steps:
                ce,z2,grad=(stat/total).tolist()
                if not math.isfinite(ce+z2+grad):
                    raise FloatingPointError("Unstable language loss")
                if regular:
                    value = replay_loss.item()/logged_steps
                    if not math.isfinite(value):
                        raise FloatingPointError("Nonfinite rehearsal loss")
                    print(f"replay {proof['regular']} loss {value:.5f}", flush=True)
                    replay_loss.zero_()
                    logged_steps = 0
                print(f"step {steps} seen {rows} targets {tokens} CE {ce:.5f} z {z2**.5:.4f} "
                      f"grad {grad:.5f} lr {rate:.8g} elapsed {time.monotonic()-t:.1f}s",flush=True)
                stat.zero_()
                total=0
            if steps in (64, 256) or steps%a.every==0 or steps==a.steps:
                if a.mode=="marker":
                    if not torch.equal(orig[:1],model.emb.weight[:1]) or not torch.equal(orig[2:],model.emb.weight[2:]):
                        raise ValueError("Marker-only run changed other embeddings")
                result,value,pure=evaluation(model,dev)
                row=dict(step=steps,total=rows,tokens=tokens,valid=result,quality=value,clean=pure)
                with (folder/"valid.jsonl").open("a") as f:
                    print(json.dumps(row),file=f)
                print(json.dumps(row),flush=True)
                state=dict(**proof,**row,model=model.state_dict())
                dump(folder/"latest.pt",state)
                if value>best:
                    best=value
                    best_step=steps
                    dump(folder/"best.pt",state)
                model.train()
            if steps==a.steps:
                break
        if steps==a.steps:
            break
        del groups, perms
    if steps!=a.steps:
        raise ValueError("Not enough training rows")
    info=dict(**proof,steps=steps,total=rows,tokens=tokens,best=best,best_step=best_step,order=order.hexdigest())
    (folder/"summary.json").write_text(json.dumps(info,indent=2)+"\n")
    print("finished",steps,rows,tokens,"peak",torch.cuda.max_memory_allocated(),flush=True)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("--train",action="store_true")
    p.add_argument("--source",required=True)
    p.add_argument("--run",required=True)
    p.add_argument("--mode",choices=["marker","all"],default="marker")
    p.add_argument("--steps",type=int,default=1024)
    p.add_argument("--batch",type=int,default=1024)
    p.add_argument("--parts",type=int,nargs="+",default=[1])
    p.add_argument("--seed",type=int,default=826109)
    p.add_argument("--dev",default="train/edge-dev.jsonl")
    p.add_argument("--lr",type=float,default=.002)
    p.add_argument("--z",type=float,default=.04)
    p.add_argument("--warmup",type=int,default=60)
    p.add_argument("--every",type=int,default=512)
    p.add_argument("--replay", type=int, nargs="+", help="Training-only ranking shard IDs")
    p.add_argument("--replay-batch", type=int, default=384)
    p.add_argument("--edge-weight", type=float, default=.25)
    p.add_argument("--keep", type=float, default=.12)
    p.add_argument("--kl", type=float, default=.75)
    main(p.parse_args())
