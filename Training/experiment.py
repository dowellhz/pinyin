"""Run the first QingPin ranking experiment on an idle GPU, using validation only."""
import argparse
from collections import defaultdict
import hashlib
import json
import math
from pathlib import Path
import random
import shutil
import time

import numpy as np
import torch
from ranker import Ranker, MAX_LENGTH, encode
from train import read_data, require_idle


def pack(rows, vocab, device):
    # A candidate's rank is never fed to the network. Keep that feature for
    # a separately measured, validation-calibrated combination at inference.
    inputs = np.zeros((len(rows),8,MAX_LENGTH),dtype=np.int16)
    inputs[:,:,0] = 2  # dummy choices must not have fully masked attention
    widths = np.zeros(len(rows), dtype=np.int16)
    labels = np.empty(len(rows),dtype=np.int64)
    counts = np.empty(len(rows),dtype=np.int64)
    for start in range(0,len(rows),2048):
        for i,row in enumerate(rows[start:start+2048],start):
            words=row["choices"]
            counts[i]=len(words)
            labels[i]=words.index(row["target"])
            width=0
            for j,word in enumerate(words):
                seq=encode(row["context"],word,vocab)
                inputs[i,j,:len(seq)]=seq
                width=max(width,len(seq))
            widths[i]=width
    data = tuple(torch.from_numpy(a).to(device) for a in (inputs,counts,labels))
    return data,widths


def schedule(widths, order, batch_size, rng):
    # First randomize the selected examples. Only group inside a checkpoint
    # interval so all length bands are represented at every evaluation.
    groups=defaultdict(list)
    for i in order:
        groups[(int(widths[i])+3)//4*4].append(i)
    batches=[(width,ids[start:start+batch_size]) for width,ids in groups.items()
             for start in range(0,len(ids),batch_size)]
    rng.shuffle(batches)
    return batches


def predict(model, data, item):
    width,indices=item
    tokens,counts,labels=data
    index=torch.as_tensor(indices,device=tokens.device,dtype=torch.long)
    subset=tokens[:,:,:width].index_select(0,index).reshape(-1,width).int()
    with torch.autocast("cuda",dtype=torch.bfloat16,enabled=tokens.is_cuda):
        raw=model(subset).float().reshape(-1,8)
    mask=torch.arange(8,device=tokens.device)[None,:]>=counts[index,None]
    return raw.masked_fill(mask,-torch.inf), labels[index]


@torch.inference_mode()
def evaluate(model, data, plan, fixed):
    model.eval()
    parts=[predict(model,data,b) for b in plan]
    scores,labels=[torch.cat(group) for group in zip(*parts)]
    if not torch.isfinite(scores[:,0]).all():
        raise RuntimeError("Nonfinite model scores")
    weights=(0.,.25,.5,1.,1.5,2.,3.,4.)
    prior=torch.arange(1,9,device=scores.device).float().log()
    totals={str(w):int(((scores-w*prior).argmax(1)==labels).sum())+fixed for w in weights}
    weight=max(weights,key=lambda w: totals[str(w)])
    return dict(model=totals["0.0"],combined=totals[str(weight)],weight=weight,grid=totals)


def save(state, path):
    temp=path.with_suffix(".part")
    torch.save(state,temp)
    temp.replace(path)


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument("--train",action="store_true",required=True)
    parser.add_argument("--data",type=Path,required=True)
    parser.add_argument("--output",type=Path,required=True)
    parser.add_argument("--batch-size",type=int,default=192)
    parser.add_argument("--seed",type=int,default=42)
    args=parser.parse_args()
    require_idle()
    if args.batch_size<1 or shutil.disk_usage(Path.cwd()).free<3*1024**3:
        raise SystemExit("Check batch size and disk")
    t0=time.monotonic()
    rows,vocab=read_data(args.data)
    n=len(rows["train"])
    if n!=1000000:
        raise ValueError("Expected corpus v2 with 1M examples")
    require_idle()
    if not torch.cuda.is_available() or not torch.cuda.is_bf16_supported():
        raise SystemExit("Requires CUDA with BF16")
    args.output.mkdir(parents=True,exist_ok=False)
    device=torch.device("cuda:0")
    rng=random.Random(args.seed)
    torch.manual_seed(args.seed)
    model=Ranker().to(device)
    opt=torch.optim.AdamW(model.parameters(),lr=2e-4,weight_decay=.01,fused=True)
    print("packing",n,"rows on",torch.cuda.get_device_name(),flush=True)
    train,widths=pack(rows["train"],vocab,device)
    valid=rows["valid"]
    singles=sum(r["choices"]==[r["target"]] for r in valid)
    scored=[r for r in valid if len(r["choices"])>1 and r["target"] in r["choices"]]
    val,vwidths=pack(scored,vocab,device)
    vplan=schedule(vwidths,range(len(scored)),args.batch_size,random.Random(0))
    baseline=dict(total=len(valid),recalled=len(scored)+singles,
                  engine=sum(r["target"] in r["choices"][:1] for r in valid))
    print("validation",baseline,"setup_seconds",round(time.monotonic()-t0,2),flush=True)
    manifest=hashlib.sha256((args.data/"manifest.json").read_bytes()).hexdigest()
    seen=0
    for epoch,stops in enumerate(((100000,300000,n),(n,)),1):
        order=list(range(n))
        rng.shuffle(order)
        start=0
        for stop in stops:
            plan=schedule(widths,order[start:stop],args.batch_size,rng)
            model.train()
            accum=torch.zeros((),device=device)
            count=0
            t=time.monotonic()
            for step,item in enumerate(plan,1):
                progress=seen/(2*n)
                factor=min(1.,(seen+args.batch_size)/40000)*(.55+.45*math.cos(math.pi*progress))
                opt.param_groups[0]["lr"]=2e-4*factor
                opt.zero_grad(set_to_none=True)
                scores,labels=predict(model,train,item)
                loss=torch.nn.functional.cross_entropy(scores,labels)
                loss.backward()
                torch.nn.utils.clip_grad_norm_(model.parameters(),1.,error_if_nonfinite=True)
                opt.step()
                seen+=len(item[1])
                accum+=loss.detach()*len(item[1])
                count+=len(item[1])
                if step%200==0 or step==len(plan):
                    value=accum.item()/count
                    print("seen",seen,"loss",round(value,4),"rows/s",round(count/(time.monotonic()-t)),
                          "peak_MiB",torch.cuda.max_memory_allocated()//1048576,flush=True)
                    accum.zero_()
                    count=0
                    t=time.monotonic()
            metric=dict(**baseline,**evaluate(model,val,vplan,singles),epoch=epoch,seen=seen,
                        seconds=round(time.monotonic()-t0,2))
            save(dict(model=model.state_dict(),vocab=vocab,metric=metric,manifest=manifest,
                      seed=args.seed,batch_size=args.batch_size),args.output/f"step-{seen}.pt")
            with (args.output/"validation.jsonl").open("a") as f:
                print(json.dumps(metric),file=f)
            print("validation",json.dumps(metric),flush=True)
            start=stop


if __name__=="__main__":
    main()
