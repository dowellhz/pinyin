"""Task adaptation for short, unsegmented bursts using only natural training clauses."""
from __future__ import annotations

from collections import Counter
import gzip
import itertools
import random
import re
from pathlib import Path

import numpy as np

from .data import (OUT, SCALE, HOM, RESERVED, PRIVATE, rows, read, save, pinyin, pools, sha, exclusions)
from .pack_rank import record, SIZE


def blocked():
    texts,keys,_=exclusions()
    for name in RESERVED:
        for line in (SCALE/name/"test.tsv").open():
            _,ctx,key,t,*_=line.rstrip("\n").split("\t")
            keys.add(key)
            texts.add(ctx+t)
    for path in (HOM/"dev.jsonl",HOM/"eval.jsonl",OUT/"strict-dev.jsonl",OUT/"strict.jsonl",
                 OUT/"general.jsonl",OUT/"short-dev.jsonl",SCALE/"bench/test.jsonl"):
        for r in rows(path):
            texts.add(r["context"]+r["target"])
            keys.add(r["keys"])
    return texts,keys


def main():
    dest=OUT/"rank"
    dest.mkdir(exist_ok=True)
    out=dest/"p11.npy.gz"
    if out.exists(): raise FileExistsError(out)
    vocab=read(OUT/"vocab.json")["tokens"]
    ids={s:i for i,s in enumerate(vocab)}
    chars={i:w for w,i in ids.items()}
    forbidden,keys=blocked()
    rng=random.Random(740080)
    selection=[]
    counts=Counter()
    seen=set()
    for meta in sorted((OUT/"train").glob("*.json")):
        file=meta.with_suffix(".u16.gz")
        if sha(file)!=read(meta)["sha"]: raise ValueError(file)
        source=read(meta)["source"]
        quota=70000 if source=="chat" else 15000
        picked=0
        with gzip.open(file,"rb") as f:
            clauses=f.read().decode("utf-16-le").split("\3")
        for raw in clauses:
            if not 5<=len(raw)<=8: continue
            text=raw[1:].translate(chars)
            if text in forbidden or any(p in text for p in PRIVATE): continue
            k="".join(pinyin(text))
            if k in keys or k in seen or not re.fullmatch("[a-z]{1,63}",k): continue
            seen.add(k)
            selection.append((source,k,text))
            picked+=1
            if picked==quota: break
        print(meta.stem,picked,flush=True)
    rng.shuffle(selection)
    with out.open("xb") as raw,gzip.GzipFile("",mode="wb",fileobj=raw,compresslevel=1,mtime=0) as f:
        for chunk in itertools.batched(selection,8192):
            candidates=pools(dict.fromkeys(k for _,k,_ in chunk))
            data=[]
            for src,k,t in chunk:
                words=candidates[k]
                if t not in words or len(words)<2 or max(map(len,words))>12: continue
                data.append(record("",words,words.index(t),ids))
                counts[src]+=1
                counts["first" if words[0]==t else "later"]+=1
            if data:
                a=np.asarray(data,dtype="<i2")
                assert a.shape[1]==SIZE
                f.write(a.tobytes())
            if counts["chat"]+counts["web"]>=500000: break
    manifest=dict(sha_gz=sha(out),vocab=sha(OUT/"vocab.json"),counts=counts,
                  rows=counts["chat"]+counts["web"],incoming=len(selection))
    save(dest/"p11.meta.json",manifest)
    print(manifest,flush=True)


if __name__=="__main__": main()
