"""Fit INT4 scales and optionally integer codes on the training data. No additional inference work."""
from __future__ import annotations

import argparse
import copy
import json
import math
from pathlib import Path
import time

import torch
import torch.nn.functional as F
from torch.nn.utils import parametrize

if __package__:
    from .int4 import quantize4
    from .branch import terms, make_tree, plan, load_shard, group_length
    from .training import vocabulary, load_model, Valid, gpu_setup, dump, digest
else:
    from int4 import quantize4
    from branch import terms, make_tree, plan, load_shard, group_length
    from training import vocabulary, load_model, Valid, gpu_setup, dump, digest


class BlockScales(torch.nn.Module):
    """Keep every forward pass representable by the on-disk quantizer."""
    def __init__(self,weight,update_codes=False):
        super().__init__()
        s,q=quantize4(weight)
        self.register_buffer("initial",torch.from_numpy(s).float().to(weight.device))
        self.register_buffer("codes",None if update_codes else torch.from_numpy(q).float().to(weight.device))
        self.change=torch.nn.Parameter(torch.zeros_like(self.initial))

    def scales(self):
        s=self.initial*(1.+self.change.clamp(-.4,.4))
        return s.half().float()

    def forward(self,w):
        if self.codes is not None:
            return (self.codes*self.scales()[:,None]).view(w.shape)
        # Alternative experiment. Use full precision shadow weights to pick
        # integer codes on the original grid. Learn the multiplier separately.
        # The zero residual passes gradients through rounding while leaving
        # exact, exportable grid values on the forward path.
        values=w.detach().view(len(self.initial),-1)/self.initial[:,None]
        q=values.round().clamp(-8,7)
        return (q*self.scales()[:,None]).view(w.shape)+(w-w.detach())


def prepare(lm,update_codes=False):
    layers=[(name,m) for name,m in lm.named_modules() if m is lm.emb or isinstance(m,torch.nn.Linear)]
    quant={}
    for name,m in layers:
        m.weight.requires_grad_(update_codes)
        grid=BlockScales(m.weight,update_codes)
        parametrize.register_parametrization(m,"weight",grid)
        quant[name]=grid
    return quant


@torch.no_grad()
def snapshot(lm,ref,grids):
    # Serialize a plain module, not framework-specific parametrizations.
    with parametrize.cached():
        state={k:lm.get_parameter(k).detach().cpu() for k in ref.state_dict() if k.removesuffix(".weight") not in grids}
        scales={}
        for name,q in grids.items():
            state[name+".weight"]=lm.get_submodule(name).weight.detach().cpu()
            scales[name]=q.scales().half().cpu()
    if set(state)!=set(ref.state_dict()): raise ValueError("Missing parameters")
    return dict(model=state,block_scales=scales)


def loss_for(model,ref,tree,labels,supervised):
    lens=tree[-1].float()
    counts=(lens>0).sum(1)
    factors=group_length(lens).pow(.85)
    with torch.no_grad():
        fp,states=terms(ref,tree,True)
    small,approx=terms(model,tree,True)
    drift=(((fp-small).square()*lens).sum(1)/counts).mean()
    kl=F.kl_div(F.log_softmax(small*factors,1),F.softmax(fp*factors,1),reduction="batchmean")
    # Hidden states of actual (unpadded) paths help constrain rare alternatives.
    mask=tree[5]
    err=(states-approx).float().square().mean(-1)
    internal=(err*mask).sum()/mask.sum()
    return drift+.5*kl+.15*internal+supervised*F.cross_entropy(small*factors,labels)


def train(a):
    if not a.train: raise SystemExit("Use --train to run a calibration")
    if (a.steps<1 or not (0<a.lr<.01) or a.batch<16 or not 0<=a.code_lr<.001
            or not 0<a.offset_lr<.01 or a.supervised<0):
        raise ValueError("Invalid hyperparameters")
    root=Path("checkpoints")/a.run
    root.mkdir(exist_ok=False,parents=True)
    gpu_setup(a.seed)
    ids=vocabulary()
    ref=load_model(a.source,device="cuda").eval()
    model=copy.deepcopy(ref)
    ref.requires_grad_(False)
    a.size=model.size
    desc=dict(args=vars(a),source=digest(a.source),vocab=digest("vocab.json"),inputs={})
    begin=time.monotonic()
    grids=prepare(model,a.code_lr>0)
    groups=[
        dict(params=[grid.change for grid in grids.values()],lr=a.lr),
        dict(params=[v for k,v in model.named_parameters() if v.requires_grad and
                     not k.endswith((".change",".original"))],lr=a.offset_lr)]
    if a.code_lr:
        groups.append(dict(params=[v for k,v in model.named_parameters() if k.endswith(".original")],
                           lr=a.code_lr))
    opt=torch.optim.AdamW(groups,weight_decay=0.,betas=(.9,.98),eps=1.e-8,fused=True)
    dev={k:Valid(k+".jsonl",ids) for k in ("valid","strict-dev","dev")}
    print("calibrate",desc,"scales",sum(v.change.numel() for v in grids.values()),flush=True)
    step=total=0
    best=-1.

    @torch.no_grad()
    def report():
        nonlocal best
        with parametrize.cached():
            results={k:v.evaluate(model)[0] for k,v in dev.items()}
        quality=sum(n/len(dev[k].labels) for k,n in results.items())/len(dev)
        row=dict(step=step,total=total,valid=results,quality=quality)
        print(json.dumps(row),flush=True)
        with (root/"valid.jsonl").open("a") as f:
            print(json.dumps(row),file=f)
        if quality>best:
            best=quality
            state=snapshot(model,ref,grids)
            dump(root/"best.pt",dict(**row,**state,**desc))
        model.train()

    report()
    meter=torch.zeros(3,device="cuda")
    for epoch,i in enumerate(a.shards):
        data,source=load_shard(i)
        desc["inputs"][str(i)]=source
        whole=torch.from_numpy(data).to("cuda")
        for indices,n,w in plan(data,a.batch,a.seed+epoch):
            step+=1
            factor=min(1.,step/100)*(.55+.45*math.cos(math.pi*step/a.steps))
            opt.param_groups[0]["lr"]=factor*a.lr
            opt.param_groups[1]["lr"]=factor*a.offset_lr
            if a.code_lr: opt.param_groups[2]["lr"]=factor*a.code_lr
            opt.zero_grad(set_to_none=True)
            batch=whole[indices]
            tree=make_tree(batch,n,w)
            with parametrize.cached(),torch.autocast("cuda",dtype=torch.bfloat16):
                loss=loss_for(model,ref,tree,batch[:,0].long(),a.supervised)
            loss.backward()
            norm=torch.nn.utils.clip_grad_norm_(model.parameters(),1.,foreach=True)
            opt.step()
            total+=len(indices)
            meter+=torch.stack([loss.detach().float(),norm.detach().float(),torch.ones_like(norm)])
            if step in (1,20,100) or step%500==0 or step==a.steps:
                v,g,count=meter.tolist()
                if not math.isfinite(v+g): raise ValueError("Nonfinite calibration loss")
                print(f"step {step} seen {total} loss {v/count:.5f} norm {g/count:.4f} "
                      f"elapsed {time.monotonic()-begin:.1f}s",flush=True)
                meter.zero_()
            if step==a.steps or step%1000==0 or step==250: report()
            if step==a.steps: break
        del data,whole
        if step==a.steps: break
    if step!=a.steps: raise ValueError("Too few training examples")
    print("finished",step,total,"peak_bytes",torch.cuda.max_memory_allocated(),flush=True)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("--train",action="store_true")
    p.add_argument("--source",required=True)
    p.add_argument("--run",required=True)
    p.add_argument("--batch",type=int,default=384)
    p.add_argument("--steps",type=int,default=8000)
    p.add_argument("--lr",type=float,default=.0016)
    p.add_argument("--offset-lr",type=float,default=1.5e-5)
    p.add_argument("--code-lr",type=float,default=0.,help="Enable straight-through code updates if positive")
    p.add_argument("--shards",type=int,nargs="+",default=[11,1,2,3,4,5,6,7,8,9,10])
    p.add_argument("--supervised",type=float,default=.08)
    p.add_argument("--seed",type=int,default=73131)
    train(p.parse_args())
