"""Ablation on unmarked boundaries between words. No anchor phrases, model or test labels."""
from __future__ import annotations

from collections import Counter
import gzip
import itertools
import random
import re
import struct

import numpy as np

from .data import OUT, ROOT, SCALE, PRIVATE, pinyin, read, rows, sha, save, dump
from .pack_rank import record, SIZE
from .sentence_train import candidates, restrict, BINARY, WORDS
from .short_train import blocked
from .leakage import short, held, heldout_signatures

SEED=219440
# Restrict to multi-character words with a full dictionary reading. No initials or singletons.
def terms(data,ids):
    n=struct.unpack_from("<I",data,4)[0]
    items={}
    for (p,) in struct.iter_unpack("<I",data[8:8+n*4]):
        a,b,c,breaks=struct.unpack_from("<BBHQ",data,p)
        if b not in (6,9) or breaks.bit_count()!=b//3-1: continue
        key=data[p+12:p+12+a].decode()
        if not re.fullmatch("[a-z]+",key): continue
        w=data[p+12+a:p+12+a+b].decode()
        if len(w)!=b//3 or not all(ch in ids for ch in w) or any(s in w for s in PRIVATE): continue
        if w not in items or c<items[w][0]: items[w]=(c,key)
    return sorted((w,k) for w,(_,k) in items.items() if "".join(pinyin(w))==k)


def exclusions():
    texts,keys=blocked()
    for path in (OUT/"compounds.jsonl",OUT/"pairs.jsonl"):
        if not path.exists(): continue
        for row in rows(path):
            keys.add(row["keys"])
            texts.add(row["target"])
    for line in (ROOT/"Tests/RankingCases.tsv").read_text().splitlines():
        if not line or line.startswith("#"): continue
        _,_,key,word=line.split("\t")
        texts.add(word)
        keys.add(key)
    return texts,keys


def join(words,forbidden,seen,rng):
    while True:
        left,a=rng.choice(words)
        right,b=rng.choice(words)
        if left==right: continue
        combined=left+right
        key=a+b
        if (combined in forbidden or key in seen or any(n in combined for n in PRIVATE)
            or key!="".join(pinyin(combined))): continue
        seen.add(key)
        yield key,combined


def natural(chars,forbidden,seen,rng):
    # New positions in actual training clauses. Include short incomplete units.
    for folder in (OUT/"train",OUT/"extra/train"):
        for meta in sorted(folder.glob("*.json")):
            path=meta.with_suffix(".u16.gz")
            info=read(meta)
            if sha(path)!=info["sha"]: raise ValueError("Invalid shard")
            with gzip.open(path,"rb") as f:
                clauses=f.read().decode("utf-16-le").split("\3")
            used=0
            for piece in reversed(clauses):
                if len(piece)<5: continue
                size=rng.randint(3,min(7,len(piece)-1))
                start=rng.randint(1,len(piece)-size)
                text=piece[start:start+size].translate(chars)
                if text in forbidden or any(v in text for v in PRIVATE): continue
                key="".join(pinyin(text))
                if not re.fullmatch("[a-z]{1,63}",key) or key in seen: continue
                seen.add(key)
                yield key,text
                used+=1
                if used>=(30000 if info["source"] in ("talk","chat") else 6500): break


def collect(stream,quota,ids,rng,stats,group):
    total=0
    for batch in itertools.batched(stream,3072):
        answers=candidates([k for k,_ in batch])
        for (_,word),options in zip(batch,answers,strict=True):
            stats[group+"_attempted"]+=1
            pool=restrict(options,word,rng)
            if not pool: continue
            if any(any(c not in ids for c in s) for s in pool): continue
            stats[group]+=1
            stats[group+"_first"]+=int(pool[0]==word)
            yield record("",pool,pool.index(word),ids)
            total+=1
            if total==quota: return
        if total//20000!=stats[group+"_progress"]:
            stats[group+"_progress"]=total//20000
            print(group,total,flush=True)
    raise ValueError("Not enough groups")


def main():
    folder=OUT/"rank"
    dest=folder/"p13.npy.gz"
    dev=OUT/"join-dev.jsonl"
    if dest.exists() or dev.exists(): raise FileExistsError(dest)
    binary=sha(BINARY)
    if sha(WORDS)!=read(SCALE/"bench/manifest.json")["dictionary"]:
        raise ValueError("Dictionary changed")
    vocab=read(OUT/"vocab.json")["tokens"]
    ids={v:i for i,v in enumerate(vocab)}
    lexicon=terms(WORDS.read_bytes(),ids)
    forbidden,seen=exclusions()
    rng=random.Random(SEED)
    combos=join(lexicon,forbidden,seen,rng)
    test=[dict(keys=k,target=t,context="") for k,t in itertools.islice(combos,10000)]
    print(len(lexicon),len(test),flush=True)
    stats=Counter()
    group1=collect(combos,153600,ids,rng,stats,"synthetic")
    group2=collect(natural(dict(enumerate(vocab)),forbidden,seen,rng),307200,ids,rng,stats,"natural")
    temp=dest.with_suffix(".pending")
    with temp.open("wb") as raw,gzip.GzipFile("",mode="wb",fileobj=raw,compresslevel=1,mtime=0) as output:
        for batch in itertools.batched(itertools.chain(group1,group2),2048):
            records=np.asarray(batch,dtype="<i2")
            if records.shape[1]!=SIZE: raise ValueError("Invalid record")
            output.write(records.tobytes())
    if sha(BINARY)!=binary: raise RuntimeError("Training engine changed")
    temp.replace(dest)
    dump(dev,test)
    spec=dict(rows=stats["synthetic"]+stats["natural"],sha_gz=sha(dest),vocab=sha(OUT/"vocab.json"),seed=SEED,
              counts=stats,dictionary=sha(WORDS),engine=binary,dev=sha(dev),terms=len(lexicon))
    save(folder/"p13.meta.json",spec)
    files=heldout_signatures()
    texts,keys,*_=held()
    proof=short(texts,keys,vocab,"p13")
    save(OUT/"join-audit.json",dict(files=files,rank=proof,reserved_texts=0,strict_spellings=0))
    print(stats,proof,flush=True)


if __name__=="__main__": main()
