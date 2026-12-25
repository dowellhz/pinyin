"""Mine naturally occurring alternatives from the production sentence decoder without any model."""
from __future__ import annotations
from collections import Counter
import gzip
import random
import re
import subprocess
import time

import numpy as np

from .data import OUT, ROOT, BASE, PRIVATE, SCALE, read, save, sha, pinyin
from .pack_rank import record, SIZE
from .short_train import blocked


BINARY=OUT/"engine-native"
WORDS=BASE/"data-v2/words.bin"
SEED=577019


def candidates(keys):
    p=subprocess.run([BINARY,WORDS],input="".join(k+"\n" for k in keys),text=True,capture_output=True,check=True)
    lines=p.stdout.splitlines()
    if len(lines)!=len(keys): raise ValueError("Misaligned decoder output")
    return [line.split("\t") if line else [] for line in lines]


def examples(path,chars,forbidden,seen,rng):
    with gzip.open(path,"rb") as f:
        clauses=f.read().decode("utf-16-le").split("\3")
    for part in clauses:
        if len(part)<5: continue
        # Also train on unfinished clauses so ranking does not rely on an end-of-turn cue.
        size=len(part)-1
        if size>10 or size>5 and rng.random()<.35:
            n=rng.randint(4,min(10,size-1))
        else: n=size
        text=part[1:1+n].translate(chars)
        if text in forbidden or any(p in text for p in PRIVATE): continue
        key="".join(pinyin(text))
        if key in seen or not re.fullmatch("[a-z]{1,63}",key): continue
        seen.add(key)
        yield key,text,n<size


def restrict(words,target,rng):
    if (len(words)<2 or target not in words or len(set(words))!=len(words)
        or any(len(w)!=len(target) or any(p in w for p in PRIVATE) for w in words)):
        return []
    if len(words)<=8: return words
    # Keep the decoder's strong hypotheses, sample additional parses uniformly.
    head=words[:4]
    if target not in head: head.append(target)
    tail=[w for w in words[4:] if w!=target]
    return head+rng.sample(tail,8-len(head))


def main():
    root=OUT/"rank"
    root.mkdir(exist_ok=True)
    dest=root/"p12.npy.gz"
    tmp=dest.with_suffix(".pending")
    if dest.exists(): raise FileExistsError(dest)
    if sha(WORDS)!=read(SCALE/"bench/manifest.json")["dictionary"]:
        raise ValueError("Dictionary changed")
    binary=sha(BINARY)
    texts,keys=blocked()
    for line in (ROOT/"Tests/RankingCases.tsv").read_text().splitlines():
        if not line or line.startswith("#"): continue
        _,_,key,word=line.split("\t")
        texts.add(word)
        keys.add(key)
    tokens=read(OUT/"vocab.json")["tokens"]
    ids={t:i for i,t in enumerate(tokens)}
    chars=dict(enumerate(tokens))
    stats=Counter()
    rng=random.Random(SEED)
    started=time.monotonic()
    hashes={}
    with tmp.open("wb") as raw,gzip.GzipFile("",mode="wb",fileobj=raw,compresslevel=1,mtime=0) as f:
        for meta in sorted((OUT/"extra/train").glob("*.json")):
            path=meta.with_suffix(".u16.gz")
            info=read(meta)
            hashes[meta.stem]=sha(path)
            if info["sha"]!=hashes[meta.stem] or info["vocab"]!=sha(OUT/"vocab.json"):
                raise ValueError("Invalid data")
            source=info["source"]
            quota=90000 if source=="talk" else 9600
            stream=examples(path,chars,texts,keys,rng)
            incoming=kept=0
            while kept<quota:
                batch=[]
                for ex in stream:
                    batch.append(ex)
                    if len(batch)>=3072: break
                if not batch: break
                incoming+=len(batch)
                alternatives=candidates([k for k,t,partial in batch])
                data=[]
                for (_,text,partial),raw_choices in zip(batch,alternatives,strict=True):
                    words=restrict(raw_choices,text,rng)
                    if not words: continue
                    data.append(record("",words,words.index(text),ids))
                    stats["first" if words[0]==text else "other"]+=1
                    stats["partial" if partial else "complete"]+=1
                    stats[source]+=1
                    kept+=1
                    if kept>=quota: break
                if data:
                    a=np.asarray(data,dtype="<i2")
                    if a.shape[1]!=SIZE: raise ValueError("Bad record")
                    f.write(a.tobytes())
            stats["queries"]+=incoming
            print(meta.stem,incoming,kept,round(time.monotonic()-started,2),flush=True)
    if len(hashes)!=36 or sha(BINARY)!=binary: raise ValueError("Input changed")
    tmp.replace(dest)
    spec=dict(rows=stats["talk"]+stats["more"],sha_gz=sha(dest),vocab=sha(OUT/"vocab.json"),seed=SEED,
              counts=stats,dictionary=sha(WORDS),engine=binary,shards=hashes)
    save(root/"p12.meta.json",spec)
    print(stats,spec["sha_gz"],flush=True)


if __name__=="__main__": main()
