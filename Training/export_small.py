"""Produce the CPU student and freeze the auxiliary weight using only validation."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import time

import numpy as np
import onnxruntime as ort
import torch
from distill import Small
from compare import RANK_COST

BASE=Path("build/qp-train/scale")
OUT=BASE/"results"


def export(path,context_limit=23):
    if not 1<=context_limit<=23: raise ValueError("Bad context limit")
    torch.set_num_threads(1)
    ort.disable_telemetry_events()
    cp=torch.load(path,map_location="cpu",weights_only=True)
    if cp["teacher"]!=json.loads((OUT/"selected.json").read_text())["sha256"]:
        raise ValueError("Different teacher")
    net=Small(cp.get("width",80),cp.get("depth",3))
    net.load_state_dict(cp["model"])
    net.eval()
    vocab=cp["vocab"]
    root=path.with_suffix("")
    if context_limit!=23: root=root.with_name(root.name+f"-ctx{context_limit}")
    root.mkdir(exist_ok=True)
    graph=root/"small.onnx"
    dummy=torch.tensor([[43,2,127,0],[43,2,12,879]],dtype=torch.int64)
    torch.onnx.export(net,(dummy,),str(graph),input_names=["ids"],output_names=["scores"],
                      dynamic_axes={"ids":{0:"batch",1:"sequence"},"scores":{0:"batch"}},
                      opset_version=17,dynamo=False)
    (root/"small-vocab.json").write_text(json.dumps(vocab,ensure_ascii=False))
    cfg=ort.SessionOptions()
    cfg.intra_op_num_threads=1
    cfg.add_session_config_entry("session.intra_op.allow_spinning","0")
    session=ort.InferenceSession(str(graph),cfg,providers=["CPUExecutionProvider"])
    val=BASE/"bench/valid.jsonl"
    with np.load(OUT/"ms-valid.npz") as f:
        ms=f["scores"]
        assert str(f["sha"])==hashlib.sha256(val.read_bytes()).hexdigest()
    small=np.zeros_like(ms)
    gold=np.full(len(ms),-1,dtype=int)
    lengths=np.ones(len(ms),dtype=np.float32)
    ctx=np.zeros(len(ms),dtype=bool)
    times=[]
    for i,line in enumerate(val.open()):
        t=json.loads(line)
        words=t["choices"]
        if t["target"] in words: gold[i]=words.index(t["target"])
        if len(words)<2: continue
        ctx[i]=bool(t["context"])
        lengths[i]=len(words[0])
        prefix=[vocab.get(c,1) for c in t["context"][-context_limit:]]+[2]
        width=len(prefix)+max(map(len,words))
        ids=np.zeros((len(words),width),np.int64)
        for j,w in enumerate(words):
            s=prefix+[vocab.get(c,1) for c in w]
            ids[j,:len(s)]=s
        start=time.perf_counter()
        scores=session.run(None,{"ids":ids})[0]
        times.append((time.perf_counter()-start)*1000)
        if i<20:
            np.testing.assert_allclose(net(torch.from_numpy(ids)).detach().numpy(),scores,atol=.0005,rtol=.0005)
        small[i,:len(scores)]=scores
    assert np.isfinite(small).all()
    print("latency",np.percentile(times,[50,95]),"baseline",int((ms.argmax(1)==gold).sum()))
    np.savez(root/"validation.npz",base=ms,student=small,gold=gold,lengths=lengths,ctx=ctx)
    best=None
    for power in (0.,.5,1.):
        for w in (0.,.01,.02,.03,.05,.07,.1,.13,.16,.2,.24,.3,.4,.5):
            base=ms+w*small/lengths[:,None]**power
            for cost in (0.,-.1,-.05,.05,.1,.2):
                wins=int(((base-cost*RANK_COST).argmax(1)==gold).sum())
                if best is None or wins>best["top1"]:
                    best=dict(top1=wins,power=power,weight=w,cost=cost)
    best.update(context_limit=context_limit,extra_teacher=cp.get("qwen"),graph=hashlib.sha256(graph.read_bytes()).hexdigest(),vocabulary=hashlib.sha256(
                (root/"small-vocab.json").read_bytes()).hexdigest(),teacher=cp["teacher"],seen=cp["seen"])
    print(best)
    (root/"small.json").write_text(json.dumps(best,indent=2)+"\n")


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("path",type=Path)
    p.add_argument("--context-limit",type=int,default=23)
    args=p.parse_args()
    export(args.path,args.context_limit)
