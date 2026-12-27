"""Freeze calibration on validation, then report exact candidate-text hits on test."""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path

import numpy as np

WEIGHTS = (0.,.25,.5,1.,1.5,2.,3.,4.)
RANK_COST = np.log(np.arange(1,9,dtype=np.float32))


def load(root, data, split):
    file=data/(split+".jsonl")
    sha=hashlib.sha256(file.read_bytes()).hexdigest()
    gold=[]
    source=[]
    widths=[]
    for line in file.read_text().splitlines():
        t=json.loads(line)
        words=t["choices"]
        source.append(t["id"].split("/")[0])
        widths.append(len(words))
        gold.append(words.index(t["target"]) if t["target"] in words else -1)
    mask=np.arange(8)[None,:]<np.array(widths)[:,None]
    graphs,scores={},{}
    for name in ("ms","qp"):
        with np.load(root/f"{name}-{split}.npz",allow_pickle=False) as obj:
            s=obj["scores"]
            if (str(obj["sha"])!=sha or not np.array_equal(np.isfinite(s),mask) or
                    not np.isneginf(s[~mask]).all()):
                raise ValueError(f"Bad score file {name}")
            graphs[name]=str(obj["graph"])
            scores[name]=s
    return np.array(gold),np.array(source),graphs,scores


def tune(base,gold):
    return max(WEIGHTS,key=lambda w: np.count_nonzero((base-w*RANK_COST).argmax(1)==gold))


def calibrate(scores,gold,graphs,selected):
    weights={name:tune(arr,gold) for name,arr in scores.items()}
    if graphs["qp"]!=selected["sha256"]:
        raise ValueError("Unrecognized checkpoint")
    weights["qp"]=selected["weight"]
    choices=[]
    for alpha in (.05,.1,.2,.35,.5,1.,2.,3.):
        blend=scores["ms"]+alpha*scores["qp"]
        w=tune(blend,gold)
        choices.append((int(((blend-w*RANK_COST).argmax(1)==gold).sum()),alpha,w))
    _,alpha,weights["blend"]=max(choices)
    return dict(graphs=graphs,weights=weights,alpha=alpha)


def summarize(gold,source,scores,params):
    weights=params["weights"]
    systems={"engine":np.broadcast_to(-RANK_COST,scores["ms"].shape),
             "ms_only":scores["ms"],"qp_only":scores["qp"],
             "ms":scores["ms"]-weights["ms"]*RANK_COST,
             "qp":scores["qp"]-weights["qp"]*RANK_COST,
             "blend":scores["ms"]+params["alpha"]*scores["qp"]-weights["blend"]*RANK_COST}
    stats={}
    for group,idx in (("all",np.ones(len(gold),dtype=bool)),("chat",source=="chat"),("web",source=="web")):
        target=gold[idx]
        result=dict(total=len(target),recalled=int((target>=0).sum()),second=int((target==1).sum()))
        hits={}
        for name,s in systems.items():
            order=np.argsort(-s[idx],axis=1,kind="stable")
            hit=order[:,0]==target
            hits[name]=hit
            result[name]=dict(top1=int(hit.sum()),top3=int((order[:,:3]==target[:,None]).sum()),
                recovered_second=int((hit & (target==1)).sum()),
                lost_first=int((~hit & (target==0)).sum()))
        for name in ("qp","blend"):
            result[name]["gain_vs_ms"]=int((hits[name] & ~hits["ms"]).sum())
            result[name]["loss_vs_ms"]=int((~hits[name] & hits["ms"]).sum())
        stats[group]=result
    return stats


def main():
    p=argparse.ArgumentParser()
    p.add_argument("folder",type=Path)
    p.add_argument("data",type=Path)
    p.add_argument("split",choices=["valid","test"])
    args=p.parse_args()
    root=args.folder
    gold,source,graphs,scores=load(root,args.data,args.split)
    path=root/"calibration.json"
    if args.split=="valid":
        chosen=json.loads((root/"selected.json").read_text())
        params=calibrate(scores,gold,graphs,chosen)
        if path.exists() and json.loads(path.read_text())!=params:
            raise ValueError("Calibration already frozen")
        path.write_text(json.dumps(params,indent=2)+"\n")
    else:
        params=json.loads(path.read_text())
        if params["graphs"]!=graphs:
            raise ValueError("Different models from validation")
    stats=summarize(gold,source,scores,params)
    (root/(args.split+"-metrics.json")).write_text(json.dumps(stats,indent=2)+"\n")
    print(params)
    print(json.dumps(stats["all"]))


if __name__=="__main__":
    main()
