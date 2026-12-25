"""Freeze the checkpoint on validation, then score fresh held-out pools on GPU."""
import json
from pathlib import Path
import random
import sys

import numpy as np
import torch

from experiment import pack, predict, schedule
from ranker import Ranker
from scale_train import VALID, OUT, checksum, require_idle


@torch.inference_mode()
def score(checkpoint,source,output):
    cp=torch.load(checkpoint,map_location="cpu",weights_only=True)
    model=Ranker()
    model.load_state_dict(cp["model"])
    model.to("cuda").eval()
    idx=[]
    rows=[]
    lines=source.read_text().splitlines()
    for i,line in enumerate(lines):
        t=json.loads(line)
        if t["choices"]:
            t["target"]=t["choices"][0]
            idx.append(i)
            rows.append(t)
    data,widths=pack(rows,cp["vocab"],torch.device("cuda"))
    pred=torch.full((len(rows),8),-torch.inf,device="cuda")
    for item in schedule(widths,range(len(rows)),cp["batch_size"],random.Random(0)):
        pred[item[1]]=predict(model,data,item)[0]
    scores=np.full((len(lines),8),-np.inf,np.float32)
    scores[idx]=pred.cpu().numpy()
    if not np.isfinite(scores[idx,0]).all(): raise ValueError("Invalid scores")
    np.savez(output,scores=scores,sha=checksum(source),graph=checksum(checkpoint))
    print(checkpoint.name,output,len(lines))


def main(split):
    require_idle()
    rows=[json.loads(s) for s in (OUT/"validation.jsonl").read_text().splitlines()]
    runs={(t["stage"],t["epoch"]):t for t in rows}
    variants={}
    for stage,epochs in (("control",[2,5]),("main",[2,5,10])):
        for n in epochs:
            t=runs[stage,n]
            cp=OUT/f"{stage}-{n}.pt"
            state=torch.load(cp,map_location="cpu",weights_only=True)
            if t!=state["metric"] or state["validation"]!=checksum(VALID): raise ValueError(cp)
            if t["updates"]!=5000*n: raise ValueError(t)
            variants[cp.stem]=dict(checkpoint=cp.name,sha256=checksum(cp),weight=t["weight"])
    old=Path("../corpus-v2-a/run-01")
    variants["previous"]=json.loads((old/"selected.json").read_text())
    best=max((2,5,10),key=lambda n:runs["main",n]["combined"])
    frozen=variants[f"main-{best}"]
    if split=="valid":
        score(OUT/frozen["checkpoint"],VALID,OUT/"qp-valid.npz")
        for file,data in [("selected.json",frozen),("variants.json",variants)]:
            p=OUT/file
            if p.exists() and json.loads(p.read_text())!=data: raise ValueError("Selection changed")
            p.write_text(json.dumps(data,indent=2)+"\n")
        print(frozen)
    elif split=="test":
        if (json.loads((OUT/"selected.json").read_text())!=frozen or
                json.loads((OUT/"variants.json").read_text())!=variants or
                json.loads(Path("calibration.json").read_text())["graphs"]["qp"]!=frozen["sha256"]):
            raise ValueError("Freeze calibration first")
        test=Path("test.jsonl")
        manifest=json.loads(Path("manifest.json").read_text())
        if checksum(test)!=manifest["files"]["test.jsonl"]: raise ValueError("Wrong test file")
        for name,opt in variants.items():
            root=old if name=="previous" else OUT
            path=root/opt["checkpoint"]
            if checksum(path)!=opt["sha256"]: raise ValueError(path)
            score(path,test,OUT/(("qp" if opt==frozen else name)+"-test.npz"))
    else: raise ValueError(split)


if __name__=="__main__": main(sys.argv[1])
