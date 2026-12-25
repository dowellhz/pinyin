"""Choose a checkpoint on validation and score the fixed candidate lists on GPU."""
import argparse
import hashlib
import json
from pathlib import Path
import random

import numpy as np
import torch
from experiment import pack, predict, schedule
from ranker import Ranker
from train import require_idle


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


@torch.inference_mode()
def run(args):
    data=args.data
    out=args.output
    manifest=json.loads((data/"manifest.json").read_text())
    require_idle()
    records=[json.loads(line) for line in (out/"validation.jsonl").read_text().splitlines()]
    if [r["seen"] for r in records]!=[100000,300000,1000000,2000000]:
        raise ValueError("Expected four completed checkpoints")
    best=max(records,key=lambda r:r["combined"])
    path=out/f'step-{best["seen"]}.pt'
    cp=torch.load(path,map_location="cpu",weights_only=True)
    if cp["metric"]!=best or cp["manifest"]!=sha(data/"manifest.json"):
        raise ValueError("Wrong checkpoint or corpus")
    frozen=dict(checkpoint=path.name,sha256=sha(path),weight=best["weight"])
    if args.split=="test":
        if json.loads((out/"selected.json").read_text())!=frozen:
            raise ValueError("Freeze selection on validation before testing")
    model=Ranker()
    model.load_state_dict(cp["model"])
    model.to("cuda").eval()
    source=data/(args.split+".jsonl")
    if sha(source)!=manifest["files"][source.name]:
        raise ValueError("Corpus changed")
    # Drop labels before inference. Use the first candidate as a dummy in pack.
    rows=[]
    idx=[]
    total=0
    for i,line in enumerate(source.read_text().splitlines()):
        t=json.loads(line)
        if t["choices"]:
            t["target"]=t["choices"][0]
            rows.append(t)
            idx.append(i)
        total+=1
    tensors,widths=pack(rows,cp["vocab"],torch.device("cuda:0"))
    scores=torch.full((len(rows),8),-torch.inf,device="cuda")
    for item in schedule(widths,range(len(rows)),cp["batch_size"],random.Random(0)):
        pred,_=predict(model,tensors,item)
        scores[item[1]]=pred
    result=np.full((total,8),-np.inf,np.float32)
    result[idx]=scores.cpu().numpy()
    if not np.isfinite(result[idx,0]).all():
        raise ValueError("Nonfinite prediction")
    np.savez(out/("qp-"+args.split+".npz"),scores=result,sha=sha(source),graph=frozen["sha256"])
    if args.split=="valid":
        (out/"selected.json").write_text(json.dumps(frozen,indent=2)+"\n")
    print(frozen,args.split,total)


if __name__=="__main__":
    parser=argparse.ArgumentParser()
    parser.add_argument("--data",type=Path,required=True)
    parser.add_argument("--output",type=Path,required=True)
    parser.add_argument("--split",choices=["valid","test"],required=True)
    run(parser.parse_args())
