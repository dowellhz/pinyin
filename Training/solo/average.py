"""Evaluate same-lineage checkpoint averages on development data. Export exactly one causal LM."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import torch

if __package__:
    from .training import gpu_setup, vocabulary, digest, Valid, checkpoint, dump
    from .model import LM
else:
    from training import gpu_setup, vocabulary, digest, Valid, checkpoint, dump
    from model import LM


def interpolate(states,weights):
    if len(weights)!=len(states) or abs(sum(weights)-1.)>1e-7 or min(weights)<0.:
        raise ValueError("Invalid interpolation coefficients")
    out={}
    for key,tensor in states[0].items():
        result=torch.zeros_like(tensor)
        for state,w in zip(states,weights,strict=True):
            if state[key].shape!=result.shape: raise ValueError("Mismatched checkpoint shapes")
            if w: result.add_(state[key],alpha=w)
        out[key]=result
    return out


@torch.inference_mode()
def main(a):
    if not a.train: raise SystemExit("Use --train for GPU evaluation")
    gpu_setup(911004)
    torch.set_num_threads(2)
    root=Path("checkpoints")
    out=root/a.run
    out.mkdir(exist_ok=False)
    base=root/("base" if a.size=="8m" else "wide")
    extend=root/("extend8" if a.size=="8m" else "extend16")
    if not (extend/"schedule.json").is_file(): raise ValueError("Incomplete training")
    points=[base/"best.pt",extend/"best.pt"]+[extend/f"lm-{n}m.pt" for n in (500,600,700,800,900)]
    hashes=[digest(p) for p in points]
    vocab=digest("vocab.json")
    parent=digest(base/"lm-1350m.pt")
    data=[]
    for i,path in enumerate(points):
        ck=checkpoint(path)
        if (ck["vocab"]!=vocab or ck["args"].get("size","8m")!=a.size or
            (i and ck.get("parent")!=parent)):
            raise ValueError("Missing common training lineage")
        data.append(ck["model"])
    model=LM(a.size).cuda().eval()
    ids=vocabulary()
    dev={k:Valid(k+".jsonl",ids) for k in ("valid","dev","strict-dev")}
    best=-1.
    for label,weight in (("original",[1.,0.]),("extended",[0.,1.]),("quarter",[.75,.25]),
                         ("half",[.5,.5]),("three-quarters",[.25,.75]),("last-five",[0.,0.]+[.2]*5)):
        weight=weight+[0.]*(len(data)-len(weight))
        params=interpolate(data,weight)
        model.load_state_dict(params)
        values={name:v.evaluate(model)[0] for name,v in dev.items()}
        quality=sum(values[name]/len(dev[name].labels) for name in dev)/len(dev)
        row=dict(label=label,weight=weight,valid=values,quality=quality)
        print(json.dumps(row),flush=True)
        with (out/"valid.jsonl").open("a") as f: print(json.dumps(row),file=f)
        if quality>best:
            best=quality
            dump(out/"best.pt",dict(**row,model=params,vocab=vocab,args=vars(a),sources=hashes))
    print("finished",best,flush=True)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("--train",action="store_true")
    p.add_argument("--size",choices=("8m","16m"),required=True)
    p.add_argument("--run",required=True)
    main(p.parse_args())
