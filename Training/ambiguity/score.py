"""Compute frozen scores. Never consume references in this step."""
import argparse
import time
from concurrent.futures import ProcessPoolExecutor
from itertools import batched
import numpy as np
import onnxruntime as ort
from reference import Reference
from .common import *


def init():
    global ms,model,vocab,config
    ms=Reference(MS)
    config=read(REF/"small.json")
    assert sha(REF/"small.onnx")==config["graph"]
    assert sha(REF/"small-vocab.json")==config["vocabulary"]
    vocab=read(REF/"small-vocab.json")
    opts=ort.SessionOptions()
    opts.intra_op_num_threads=1
    opts.inter_op_num_threads=1
    opts.add_session_config_entry("session.intra_op.allow_spinning","0")
    model=ort.InferenceSession(str(REF/"small.onnx"),opts,providers=["CPUExecutionProvider"])


def infer(batch):
    result=np.zeros((2,len(batch),8),np.float32)
    result[0].fill(-np.inf)
    for i,(ctx,words) in enumerate(batch):
        n=len(words)
        if not n: continue
        if n==1:
            result[0,i,0]=0
            continue
        result[0,i,:n]=ms.scores(ctx,words)
        prefix=[vocab.get(c,1) for c in ctx[-config["context_limit"]:]]+[2]
        ids=np.zeros((n,len(prefix)+max(map(len,words))),np.int64)
        for j,w in enumerate(words):
            seq=prefix+[vocab.get(c,1) for c in w]
            ids[j,:len(seq)]=seq
        result[1,i,:n]=model.run(None,{"ids":ids})[0]
    return result


def compute(name,jobs):
    path=NEW/(name+".jsonl")
    def tasks():
        for r in rows(path):
            yield (r["context"],r["choices"])
    t=time.monotonic()
    arrays=[]
    with ProcessPoolExecutor(jobs,initializer=init) as pool:
        for i,s in enumerate(pool.map(infer,batched(tasks(),200))):
            arrays.append(s)
            if (i+1)%50==0: print(name,(i+1)*200,round(time.monotonic()-t,2),flush=True)
    base,student=np.concatenate(arrays,axis=1)
    assert np.isfinite(student).all()
    np.savez(NEW/(name+".npz"),base=base,student=student,sha=sha(path),
             small=sha(REF/"small.onnx"),ms=sha(MS/"lm_step.ort"))
    print(name,len(base),round(time.monotonic()-t,2),flush=True)


def load(name):
    path=NEW/(name+".jsonl")
    with np.load(NEW/(name+".npz"),allow_pickle=False) as f:
        if str(f["sha"])!=sha(path) or str(f["small"])!=sha(REF/"small.onnx") or str(f["ms"])!=sha(MS/"lm_step.ort"):
            raise ValueError("Frozen score mismatch")
        base,student=f["base"],f["student"]
    records=list(rows(path))
    lengths=np.array([len(r["choices"][0]) if r["choices"] else 1 for r in records],np.float32)
    combined=base+student*(.4/lengths[:,None])
    return records,base,student,combined


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("sets",nargs="+")
    p.add_argument("--jobs",type=int,default=3)
    a=p.parse_args()
    for name in a.sets: compute(name,a.jobs)
