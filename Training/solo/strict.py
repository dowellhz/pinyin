"""Reserve new documents with previously unused full spellings and no raw text match."""
from __future__ import annotations
import ahocorasick
from .data import (OUT, SCALE, BASE, HOM, OLD, SOURCES, PRIVATE, RESERVED, CUT, CLEAN, PERSONAL, NOISE,
                   CONVERT, rows, documents, pools, pinyin, read, save, dump, sha, exclusions, number)
from collections import Counter
import gzip
import random
import re
import json

SALT=978013


def exclude_pretraining(candidates):
    """Filter any held-out text that appears even as a substring of a packed training clause."""
    ids={t:chr(i) for i,t in enumerate(read(OUT/"vocab.json")["tokens"])}
    tree=ahocorasick.Automaton()
    for key,item in candidates.items():
        s=item["context"]+item["target"]
        encoded="".join(ids.get(c,"\1") for c in s)
        if "\1" not in encoded:
            tree.add_word(encoded,key)
    tree.make_automaton()
    matches=set()
    for p in sorted((OUT/"train").glob("*.json")):
        path=p.with_suffix(".u16.gz")
        if sha(path)!=read(p)["sha"]: raise ValueError("Training checksum failed")
        with gzip.open(path,"rb") as f:
            for _,key in tree.iter(f.read().decode("utf-16-le")): matches.add(key)
    print("raw matches removed",len(matches),flush=True)
    for k in matches: candidates.pop(k)


def reserve():
    banned,keys,docs=exclusions()
    for file in RESERVED:
        with (SCALE/file/"test.tsv").open() as f:
            for line in f:
                uid,ctx,k,t,_=line.rstrip("\n").split("\t",4)
                docs.add(uid.rsplit("/",1)[0])
                keys.add(k)
                banned.add(ctx+t)
    for path in (OUT/"general.jsonl", HOM/"eval.jsonl", HOM/"dev.jsonl", SCALE/"bench/test.jsonl"):
        for r in rows(path):
            docs.add(r["id"].rsplit("/",1)[0])
            keys.add(r["keys"])
            banned.add(r["context"]+r["target"])
    candidates={}
    texts=set()
    for source,(start,end) in SOURCES.items():
        rng=random.Random(SALT)
        count=0
        for sid,raw in documents(source,start,end):
            doc=source+"/"+sid
            if doc in docs: continue
            parts=[t.replace(" ","") for t in json.loads(raw)] if source=="chat" else [raw]
            clauses=[]
            for part in parts:
                for item in CUT.split(part):
                    frag=item.strip(" “”“”‘’（）《》")
                    if CLEAN.fullmatch(frag) and not NOISE.search(frag) and not PERSONAL.search(frag):
                        clauses.append(frag)
            if not clauses: continue
            rng.shuffle(clauses)
            for frag in clauses:
                text=CONVERT.convert(frag)
                if not CLEAN.fullmatch(text) or text in banned or text in texts or any(p in text for p in PRIVATE):
                    continue
                h=number("strict-v1-"+text)
                n=len(text) if h%7==0 and len(text)<=10 else min(len(text)-2,2+(h//10)%5)
                key="".join(pinyin(text)[-n:])
                if key in keys or key in candidates or not re.fullmatch("[a-z]{1,63}",key):
                    continue
                candidates[key]=dict(id=doc+"/strict",context=text[:-n],target=text[-n:],keys=key)
                texts.add(text)
                count+=1
                break
            if count>=100000: break
        print("initial",source,count,flush=True)
    keyset=set(candidates)
    possible={r["id"].rsplit("/",1)[0] for r in candidates.values()}
    for folder in (BASE/"data-v1",OLD):
        for r in rows(folder/"train.jsonl"):
            possible.discard(r["id"].rsplit("/",1)[0])
            keyset.discard(r["keys"])
            texts.discard(r["context"]+r["target"])
    for p in sorted((SCALE/"parts").glob("p*.tsv.gz")):
        with gzip.open(p,"rt") as f:
            for line in f:
                uid,ctx,k,t,_=line.rstrip("\n").split("\t",4)
                possible.discard(uid.rsplit("/",1)[0])
                keyset.discard(k)
                texts.discard(ctx+t)
    kept={k:r for k,r in candidates.items() if k in keyset and r["context"]+r["target"] in texts
          and r["id"].rsplit("/",1)[0] in possible}
    print("after previous splits",len(kept),flush=True)
    exclude_pretraining(kept)
    counts=Counter(r["id"].split("/")[0] for r in kept.values())
    print("available",counts,flush=True)
    n=min(min(counts[s] for s in SOURCES),20000)
    if n<5000: raise ValueError("Insufficient held-out data")
    rng=random.Random(SALT)
    chosen={"strict-dev":[],"strict":[]}
    for source in SOURCES:
        group=[r for r in kept.values() if r["id"].startswith(source+"/")]
        items=rng.sample(group,n)
        chosen["strict-dev"].extend(items[:n//4])
        chosen["strict"].extend(items[n//4:])
    manifest={}
    for name,subset in chosen.items():
        path=OUT/(name+".jsonl")
        if path.exists(): raise FileExistsError(path)
        rng.shuffle(subset)
        cache=pools(dict.fromkeys(r["keys"] for r in subset))
        for r in subset: r["choices"]=cache[r["keys"]]
        dump(path,subset)
        manifest[name]=dict(sha=sha(path),count=len(subset),seed=SALT)
        print(name,manifest[name],flush=True)
    save(OUT/"strict.json",manifest)


if __name__=="__main__": reserve()
