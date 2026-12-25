"""Fine-tune the causal scorer on naturally recalled alternatives. No external model required."""
from __future__ import annotations
import argparse
import copy
import hashlib
import json
import math
import time
from pathlib import Path

import numpy as np
import torch
import torch.nn.functional as F

if __package__:
    from .branch import make_tree, terms, plan, load_shard, check, group_length
    from .training import gpu_setup, digest, dump, load_model, vocabulary, Valid
    from .loss import ce_grad
    from .model import Z
else:
    from branch import make_tree, terms, plan, load_shard, check, group_length
    from training import gpu_setup, digest, dump, load_model, vocabulary, Valid
    from loss import ce_grad
    from model import Z


def objective(lm,ref,tree,labels,a):
    lengths=tree[-1]
    if a.lm:
        scores,states=terms(lm,tree,True)
    else:
        scores=terms(lm,tree)
    factor=group_length(lengths).pow(a.power)*a.scale
    logits=scores*factor
    loss=F.cross_entropy(logits,labels)
    if ref is not None:
        with torch.no_grad():
            teacher=terms(ref,tree)
        if a.keep:
            per_word=((teacher-scores)**2*lengths).sum(1)/(lengths>0).sum(1)
            loss=loss+a.keep*per_word.mean()
        if a.kl:
            t=a.temperature
            loss=loss+a.kl*t*t*F.kl_div(F.log_softmax(logits/t,1),F.softmax(teacher*factor/t,1),
                                        reduction="batchmean")
    if a.lm:
        # Auxiliary exact likelihood on all characters of the observed word.
        row=torch.arange(len(labels),device=labels.device)
        gold=tree[3][row,labels]
        gold_state=states[row,labels]
        full=F.linear(gold_state,lm.emb.weight,lm.bias)
        # Synthetic scalar with exactly the derivative of the masked language loss.
        g,_=ce_grad(full,gold,a.lm_norm*len(labels),Z,.04)
        aux=(full*g).sum()
        loss=loss+a.lm*(aux-aux.detach())
    return loss


def evaluate(lm,dev):
    return {k:v.evaluate(lm) for k,v in dev.items()}


def quality(s,dev):
    # Equal emphasis on ordinary input, new full spellings and homophones.
    return sum(s[k][0]/len(v.labels) for k,v in dev.items())/len(dev)


def main(a):
    if not a.train: raise SystemExit("Specify --train to use the GPU")
    if (a.steps<1 or a.batch<8 or not (0<a.lr<.001) or a.temperature<=0 or a.warmup<=0
        or min(a.kl,a.keep,a.lm)<0 or a.teacher and not (a.keep or a.kl)):
        raise ValueError("Invalid training options")
    out=Path("checkpoints")/a.run
    out.mkdir(parents=True,exist_ok=False)
    gpu_setup(a.seed)
    ids=vocabulary()
    model=load_model(a.source,device="cuda")
    a.size=model.size
    torch.set_float32_matmul_precision("highest")
    with torch.no_grad(): check(model,ids,"cuda")
    torch.set_float32_matmul_precision("high")
    ref=None
    if a.keep or a.kl:
        # Optional distillation from a larger QingPin LM. It must share our exact vocabulary.
        ref=load_model(a.teacher,device="cuda") if a.teacher else copy.deepcopy(model)
        ref.eval().requires_grad_(False)
    opt=torch.optim.AdamW(model.parameters(),lr=a.lr,betas=(.9,.98),weight_decay=.02,fused=True)
    dev={k:Valid(k+".jsonl",ids) for k in ["valid","dev","strict-dev"]}
    initial=evaluate(model,dev)
    # In a separately evaluated intervention, retain its best new checkpoint
    # even if the unchanged parent is stronger. The parent remains a control.
    best=-1. if a.separate else quality(initial,dev)
    desc=dict(args=vars(a),source=digest(a.source),vocab=digest("vocab.json"),inputs={},
              teacher=digest(a.teacher) if a.teacher else None,initial=initial)
    print("start",desc,initial,flush=True)
    step=total=0
    order=hashlib.sha256()
    t=time.monotonic()
    meter=torch.zeros(3,device="cuda")

    def report(name):
        nonlocal best
        values=evaluate(model,dev)
        rank=quality(values,dev)
        row=dict(total=total,step=step,valid=values,quality=rank,epoch=name)
        print(json.dumps(row),flush=True)
        with (out/"valid.jsonl").open("a") as f:
            print(json.dumps(row),file=f)
        record=dict(**row,**desc,model=model.state_dict())
        dump(out/"latest.pt",record)
        if rank>best:
            best=rank
            dump(out/"best.pt",record)
        model.train()

    for epoch,i in enumerate(a.shards):
        data,source=load_shard(i)
        desc["inputs"][str(i)]=source
        order.update(bytes.fromhex(source))
        whole=torch.from_numpy(data).to("cuda")
        print("training on shard",i,len(data),flush=True)
        model.train()
        for rows,n,w in plan(data,a.batch,a.seed+epoch,order):
            step+=1
            rate=a.lr*min(1.,step/a.warmup)*(.55+.45*math.cos(math.pi*min(1,step/a.steps)))
            opt.param_groups[0]["lr"]=rate
            batch=whole[rows]
            tree=make_tree(batch,n,w)
            y=batch[:,0].long()
            opt.zero_grad(set_to_none=True)
            with torch.autocast("cuda",dtype=torch.bfloat16):
                loss=objective(model,ref,tree,y,a)
            loss.backward()
            grad=torch.nn.utils.clip_grad_norm_(model.parameters(),1.,foreach=True)
            opt.step()
            meter+=torch.stack([loss.detach().float(),grad.detach(),torch.ones_like(grad)])
            total+=len(batch)
            if step in (1,25) or step%1000==0 or step>=a.steps:
                v,g,m=meter.tolist()
                if not math.isfinite(v+g): raise FloatingPointError("Nonfinite loss")
                print(f"step {step} seen {total} loss {v/m:.4f} norm {g/m:.4f} lr {rate:.8f} "
                      f"elapsed {time.monotonic()-t:.1f}s",flush=True)
                meter.zero_()
            if step in (200,700) or step==a.steps:
                report(f"{i}-{step}")
            if step>=a.steps: break
        if step>=a.steps: break
        report(str(i))
        del whole,data
    if step!=a.steps: raise ValueError("Too few training examples")
    info=dict(**desc,steps=step,total=total,order=order.hexdigest(),best=best)
    (out/"summary.json").write_text(json.dumps(info,indent=2)+"\n")
    print("finished",step,total,"peak_bytes",torch.cuda.max_memory_allocated(),flush=True)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("--train",action="store_true")
    p.add_argument("--source",required=True)
    p.add_argument("--run",required=True)
    p.add_argument("--seed",type=int,default=67343)
    p.add_argument("--batch",type=int,default=384)
    p.add_argument("--steps",type=int,default=24500)
    p.add_argument("--warmup",type=int,default=300)
    p.add_argument("--lr",type=float,default=3e-5)
    p.add_argument("--power",type=float,default=.85)
    p.add_argument("--scale",type=float,default=1.)
    p.add_argument("--keep",type=float,default=.05)
    p.add_argument("--kl",type=float,default=.12)
    p.add_argument("--teacher",help="Optional larger QingPin checkpoint, training only")
    p.add_argument("--separate",action="store_true",help="Keep best post-adaptation checkpoint for comparison")
    p.add_argument("--temperature",type=float,default=1.)
    p.add_argument("--lm",type=float,default=0.)
    p.add_argument("--lm-norm",type=float,default=3.5)
    p.add_argument("--shards",type=int,nargs="+",default=list(range(1,11)))
    main(p.parse_args())
