"""Controlled low-dose paired annotation experiment on development data only."""
from __future__ import annotations
import argparse
from collections import Counter
import json
import time
from pathlib import Path

import numpy as np
import torch
import torch.nn.functional as F

if __package__:
    from .training import load_model, vocabulary, Valid, gpu_setup, digest
    from .pack_rank import record
    from .branch import shape, make_tree, terms
else:
    from training import load_model, vocabulary, Valid, gpu_setup, digest
    from pack_rank import record
    from branch import shape, make_tree, terms


def examples(file,ids):
    table=[]
    targets=[]
    stats=Counter()
    seen=set()
    keys=set()
    for line in Path(file).open():
        row=json.loads(line)
        if row["id"] in seen: raise ValueError("Repeated control was not consolidated")
        seen.add(row["id"])
        options=(row["left"],row["right"])
        if row["value"] is None or row["target"] not in options:
            stats["skipped"]+=1
            continue
        if row["left"]==row["right"] or any(w not in row["choices"] for w in options):
            raise ValueError("Unverified pair")
        value=row["value"]
        keys.add(row["keys"])
        original=float(row["target"]==row["left"])
        evidence=.5+.48*value
        # Separate confidence calibration from directional corrections.
        confidence=.5+abs(evidence-.5)
        smoothed=confidence if original else 1.-confidence
        stats[row["grade"]]+=1
        table.append(record(row["context"],options,1-int(original),ids))
        targets.append((original,smoothed,evidence))
    print(file,dict(stats),len(table),len(keys),flush=True)
    return np.array(table,dtype=np.int16),np.array(targets,dtype=np.float32),keys


def summary(lm,dev,keys):
    result={}
    for k,val in dev.items():
        pred=val.predictions(lm).argmax(1)
        hit=(pred==val.labels).cpu().numpy()
        result[k]=int(hit.sum())
        if k=="dev":
            related=np.array([key in keys for key in val.spellings])
            result["same"]=int(hit[related].sum())
            result["same_n"]=int(related.sum())
            result["other"]=int(hit[~related].sum())
    return result


def run(a):
    if not a.train: raise SystemExit("Use --train for GPU measurements")
    gpu_setup(751510)
    ids=vocabulary()
    main=load_model(a.source,device="cuda").eval()
    dev={k:Valid(k+".jsonl",ids) for k in ("valid","dev","strict-dev")}
    dev["dev"].spellings=[json.loads(r)["keys"] for r in Path("dev.jsonl").open()]
    out=Path("checkpoints")/a.run
    out.mkdir(exist_ok=False,parents=True)
    start=time.monotonic()
    results=[]
    for path in a.label_files:
        data,y,keys=examples(path,ids)
        batch=torch.as_tensor(data,device="cuda")
        targets=torch.as_tensor(y,device="cuda")
        n,w=shape(data)
        stats=dict(labels=digest(path),file=path,base=summary(main,dev,keys),arms=[])
        results.append(stats)
        print(stats,flush=True)
        for seed in a.seeds:
            for j,arm in enumerate(("original","confidence","review")):
                torch.manual_seed(seed)
                model=load_model(a.source,device="cuda").train()
                opt=torch.optim.AdamW(model.parameters(),lr=a.lr,weight_decay=.01,betas=(.9,.98),fused=True)
                rng=np.random.default_rng(seed)
                for epoch in range(a.epochs):
                    order=rng.permutation(len(data))
                    loss_avg=torch.zeros((),device="cuda")
                    for k in range(0,len(data),a.batch):
                        idx=order[k:k+a.batch]
                        ind=torch.as_tensor(idx,device="cuda")
                        tree=make_tree(batch[ind],int(n[idx].max()),int(w[idx].max()))
                        opt.zero_grad(set_to_none=True)
                        with torch.autocast("cuda",dtype=torch.bfloat16):
                            scores=terms(model,tree)
                            logits=(scores[:,0]-scores[:,1])*2.
                            loss=F.binary_cross_entropy_with_logits(logits,targets[ind,j])
                        loss.backward()
                        torch.nn.utils.clip_grad_norm_(model.parameters(),1.,foreach=True)
                        opt.step()
                        loss_avg+=len(idx)*loss.detach()
                    if epoch+1 in (1,a.epochs):
                        row=dict(arm=arm,seed=seed,epoch=epoch+1,loss=float(loss_avg/len(data)),
                                 **summary(model,dev,keys))
                        stats["arms"].append(row)
                        print(json.dumps(row),flush=True)
                        model.train()
                del model,opt
        (out/"results.json").write_text(json.dumps(dict(args=vars(a),source=digest(a.source),
                 results=results),indent=2))
    print("finished",round(time.monotonic()-start,2),flush=True)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("--train",action="store_true")
    p.add_argument("--source",required=True)
    p.add_argument("--run",required=True)
    p.add_argument("--label-files",nargs="+",default=["labels.jsonl","prior-labels.jsonl"])
    p.add_argument("--seeds",type=int,nargs="+",default=[401,971,2709])
    p.add_argument("--lr",type=float,default=.00001)
    p.add_argument("--batch",type=int,default=32)
    p.add_argument("--epochs",type=int,default=4)
    run(p.parse_args())
