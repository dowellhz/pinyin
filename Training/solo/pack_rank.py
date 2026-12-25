"""Convert training-only candidates to compact CPU shards. Exclude private and artificial entries."""
from __future__ import annotations
from array import array
from collections import Counter
import argparse
import gzip
import hashlib
import json
from pathlib import Path
import time

import numpy as np

CTX=21
WIDTH=12
SLOTS=8
START=4+SLOTS
SIZE=START+CTX+SLOTS*WIDTH


def digest(path):
    with Path(path).open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def record(ctx,words,gold,ids):
    left=[2]+[ids.get(c,1) for c in ctx[-(CTX-1):]]
    lens=[len(w) for w in words]
    n=len(words)
    if not (2<=n<=SLOTS and len(set(words))==n and 0<=gold<n and min(lens)>0 and max(lens)<=WIDTH):
        raise ValueError("Invalid training record")
    row=[gold,n,len(left),max(lens)]+lens+[0]*(SLOTS-n)+left+[0]*(CTX-len(left))
    for w in words:
        row.extend(ids.get(c,1) for c in w)
        row.extend([0]*(WIDTH-len(w)))
    row.extend([0]*((SLOTS-n)*WIDTH))
    return row


def prepare(src,dst,num):
    t=time.monotonic()
    vocab=Path("vocab.json")
    ids={s:i for i,s in enumerate(json.loads(vocab.read_text())["tokens"])}
    if len(ids)!=12288 or ids.get("<bos>")!=2: raise ValueError("Invalid vocabulary")
    group=f"p{num:02}"
    path=src/(group+".tsv.gz")
    expected=json.loads((src/(group+".json")).read_text())
    if digest(path)!=expected["sha256"]: raise ValueError("Input digest mismatch")
    names=set()
    # The private seed records are stored first by assemble.py. They are exclusions only.
    with gzip.open(path,"rt") as f:
        for _ in range(expected["counts"].get("private", 0)):
            uid,ctx,k,tgt,_=next(f).split("\t",4)
            if not uid.startswith("private/"): raise ValueError("Unexpected seed order")
            names.add(tgt)
    out=dst/(group+".npy")
    meta=dst/(group+".json")
    buf=array("h")
    counts=Counter()
    with gzip.open(path,"rt") as f:
        for line in f:
            uid,ctx,key,tgt,*words=line.rstrip("\n").split("\t")
            kind=uid.split("/",1)[0]
            if kind not in ("chat","web") or any(w in line or w in ctx+tgt for w in names):
                counts["excluded"]+=1
                continue
            counts[kind]+=1
            if len(words)>SLOTS or max(map(len,words))>WIDTH:
                counts["length"]+=1
                continue
            buf.extend(record(ctx,words,words.index(tgt),ids))
    if sum(counts[k] for k in ("excluded","chat","web"))!=1_000_000:
        raise ValueError("Incomplete source")
    data=np.frombuffer(buf,dtype="<i2").reshape(-1,SIZE)
    if out.exists() or meta.exists(): raise FileExistsError(out)
    if len(data)<800_000: raise ValueError("Unexpected filtering")
    np.save(out,data,allow_pickle=False)
    manifest=dict(sha=digest(out),vocab=digest(vocab),source=expected["sha256"],rows=len(data),counts=counts)
    meta.write_text(json.dumps(manifest))
    print(group,counts,len(data),round(time.monotonic()-t,2),flush=True)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("--src",type=Path,default=Path(".."))
    p.add_argument("--dst",type=Path,default=Path("rank"))
    p.add_argument("indices",type=int,nargs="+")
    a=p.parse_args()
    a.dst.mkdir(exist_ok=True)
    for n in a.indices: prepare(a.src,a.dst,n)
