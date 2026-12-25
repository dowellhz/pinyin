"""Matched-update training of a fixed-size ranker on nested million-row shards."""
import argparse
import gzip
import hashlib
import json
import math
from pathlib import Path
import random
import shutil
import time

import numpy as np
import torch
from experiment import Ranker, evaluate, pack, predict, require_idle, save, schedule

BATCH=200
M=1000000
OUT=Path("results")
VALID=Path("../corpus-v2-a/data-v2/valid.jsonl")


def checksum(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def prepare(n,vocab,device):
    path=Path(f"p{n:02}.tsv.gz")
    sha=checksum(path)
    if sha!=json.loads(Path(f"p{n:02}.json").read_text())["sha256"]: raise ValueError(path)
    rows=[]
    with gzip.open(path,"rt") as f:
        for line in f:
            uid,ctx,key,t,*words=line.rstrip("\n").split("\t")
            if len(words)<2 or len(words)>8 or t not in words: raise ValueError(uid)
            rows.append(dict(context=ctx,target=t,choices=words))
    if len(rows)!=M: raise ValueError("Expected 1M records")
    data,widths=pack(rows,vocab,device)
    return data,widths,sha


def plan(widths,n):
    rng=np.random.default_rng(42+n)
    perm=rng.permutation(len(widths))
    order=perm[np.argsort(widths[perm],kind="stable")].reshape(-1,BATCH)
    rng.shuffle(order)
    sizes=widths[order].max(axis=1)
    return zip(sizes.tolist(),torch.from_numpy(order).to("cuda").unbind())


def run(a):
    require_idle()
    if shutil.disk_usage(".").free<3*1024**3: raise SystemExit("Low disk space")
    if not torch.cuda.is_available() or not torch.cuda.is_bf16_supported():
        raise SystemExit("Need CUDA with BF16")
    OUT.mkdir(exist_ok=True)
    device=torch.device("cuda:0")
    torch.manual_seed(42)
    vocab={w:i for i,w in enumerate(json.loads(Path("tokens.json").read_text()))}
    model=Ranker().to(device)
    opt=torch.optim.AdamW(model.parameters(),lr=2e-4,weight_decay=.01,fused=True)
    state=OUT/(a.stage+"-latest.pt")
    start=0
    hashes=[]
    if state.exists() or a.stage=="main":
        path=state if state.exists() else OUT/"shared.pt"
        cp=torch.load(path,map_location="cpu",weights_only=True)
        if cp["vocab"]!=vocab: raise ValueError("Different vocabulary")
        start=cp["metric"]["epoch"]
        hashes=cp["shards"]
        model.load_state_dict(cp["model"])
        opt.load_state_dict(cp["optimizer"])
        del cp
    valid=[json.loads(s) for s in VALID.read_text().splitlines()]
    singles=sum(t["choices"]==[t["target"]] for t in valid)
    scored=[t for t in valid if len(t["choices"])>1 and t["target"] in t["choices"]]
    val,vwidths=pack(scored,vocab,device)
    vplan=schedule(vwidths,range(len(scored)),BATCH,random.Random(0))
    baseline=dict(total=len(valid),recalled=len(scored)+singles,
                  engine=sum(r["target"] in r["choices"][:1] for r in valid))
    print("start",a.stage,start,baseline,checksum(VALID))
    prev=None
    for n in range(start+1,a.through+1):
        idx=n if a.stage=="main" else 1
        if not Path(f"p{idx:02}.json").exists():
            print("No next shard, saved and exiting")
            return
        t0=time.monotonic()
        if prev!=idx:
            print("loading",idx)
            data,widths,sha=prepare(idx,vocab,device)
            prev=idx
        hashes.append(sha)
        print("epoch",n,"loaded",round(time.monotonic()-t0,2))
        model.train()
        total=torch.zeros((),device=device)
        t=time.monotonic()
        for step,item in enumerate(plan(widths,n),1):
            seen=(n-1)*M+(step-1)*BATCH
            factor=min(1.,(seen+BATCH)/40000)*(.55+.45*math.cos(math.pi*seen/(10*M)))
            opt.param_groups[0]["lr"]=2e-4*factor
            opt.zero_grad(set_to_none=True)
            scores,labels=predict(model,data,item)
            loss=torch.nn.functional.cross_entropy(scores,labels)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(model.parameters(),1.,error_if_nonfinite=True)
            opt.step()
            total+=loss.detach()
            if step%500==0:
                print("seen",seen+BATCH,"loss",round(total.item()/500,4),"rows/s",
                      round(500*BATCH/(time.monotonic()-t)),"peak_MiB",torch.cuda.max_memory_allocated()//1048576)
                total.zero_()
                t=time.monotonic()
        metric=dict(**baseline,**evaluate(model,val,vplan,singles),epoch=n,seen=n*M,unique=idx*M,
                    updates=n*M//BATCH,stage=a.stage,seconds=round(time.monotonic()-t0,2))
        cp=dict(model=model.state_dict(),vocab=vocab,metric=metric,
                shards=hashes,seed=42,batch_size=BATCH,validation=checksum(VALID))
        if n in (1,2,5,10): save(cp,OUT/f"{a.stage}-{n}.pt")
        cp["optimizer"]=opt.state_dict()
        if n==1: save(cp,OUT/"shared.pt")
        save(cp,state)
        with (OUT/"validation.jsonl").open("a") as f: print(json.dumps(metric),file=f)
        print("validation",json.dumps(metric))


if __name__=="__main__":
    parser=argparse.ArgumentParser()
    parser.add_argument("--train",required=True,action="store_true")
    parser.add_argument("stage",choices=["control","main"])
    parser.add_argument("through",type=int,choices=range(1,11))
    run(parser.parse_args())
