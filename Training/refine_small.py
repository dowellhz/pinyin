"""Fine-tune small scorers on the Qwen pair scores. No validation data here."""
import argparse
import hashlib
import json
from pathlib import Path

import numpy as np
import torch
from distill import Small, OUT
from experiment import pack, save
from fetch_qwen import REV
from train import require_idle


def run(model_id):
    path=Path("pairs.jsonl")
    rows=[json.loads(line) for line in path.read_text().splitlines()]
    with np.load("pairs.npz",allow_pickle=False) as data:
        if str(data["sha"])!=hashlib.sha256(path.read_bytes()).hexdigest() or str(data["revision"])!=REV:
            raise ValueError("Wrong labels")
        scores=data["scores"]
    if scores.shape!=(len(rows),2) or not np.isfinite(scores).all(): raise ValueError("Invalid targets")
    cp=torch.load(OUT/(model_id+".pt"),map_location="cpu",weights_only=True)
    small=Small(cp.get("width",80),cp.get("depth",3))
    small.load_state_dict(cp["model"])
    small.cuda().train()
    examples=[dict(context=x,choices=[a,b],target=[a,b][t]) for x,a,b,t in rows]
    (ids,_,labels),widths=pack(examples,cp["vocab"],torch.device("cuda"))
    ids=ids[:,:2,:].contiguous()
    soft=torch.softmax(torch.from_numpy(scores).cuda()/2.,dim=1)
    rng=np.random.default_rng(8000)
    opt=torch.optim.AdamW(small.parameters(),lr=2e-5,fused=True)
    for epoch in range(2):
        order=rng.permutation(len(rows))
        order=order[np.argsort(widths[order],kind="stable")].reshape(-1,120)
        rng.shuffle(order)
        accum=torch.zeros((),device="cuda")
        for part in order:
            ix=torch.from_numpy(part).cuda()
            width=int(widths[part].max())
            opt.zero_grad(set_to_none=True)
            with torch.autocast("cuda",dtype=torch.bfloat16):
                z=small(ids[ix,:,:width].reshape(-1,width).int()).reshape(-1,2).float()
            kl=-(soft[ix]*torch.log_softmax(z/2.,dim=1)).sum(1).mean()
            loss=4*.75*kl+.25*torch.nn.functional.cross_entropy(z,labels[ix])
            loss.backward()
            torch.nn.utils.clip_grad_norm_(small.parameters(),1.,error_if_nonfinite=True)
            opt.step()
            accum+=loss.detach()
        print(model_id,epoch,accum.item()/len(order))
    cp.update(model=small.state_dict(),qwen=REV,extra_pairs=len(rows),extra_epochs=2)
    save(cp,OUT/(model_id+"-qwen.pt"))


if __name__=="__main__":
    parser=argparse.ArgumentParser()
    parser.add_argument("--train",action="store_true",required=True)
    parser.add_argument("models",nargs="+")
    args=parser.parse_args()
    require_idle()
    for model_id in args.models: run(model_id)
