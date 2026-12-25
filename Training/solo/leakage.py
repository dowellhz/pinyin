"""Audit held-out splits against the exact training inputs, without running any predictions."""
from __future__ import annotations

from collections import Counter
import gzip
import argparse

import ahocorasick
import numpy as np

from .data import OUT, SCALE, PRIVATE, pinyin
from .pack_rank import SIZE, START, CTX, WIDTH, SLOTS
from .measure import FINAL, heldout_signatures, read, rows, save, sha


def held():
    texts=set()
    strict=set()
    docs=set()
    totals=Counter()
    coincidences=Counter()
    for split,path in FINAL.items():
        for r in rows(path):
            text=r["context"]+r["target"]
            doc=r["id"].rsplit("/",1)[0]
            if text in texts or doc in docs:
                raise ValueError("Non-disjoint held-out inputs")
            if len(text)<5 or not doc.startswith(("chat/","web/")):
                raise ValueError("Unexpected reserved input")
            # Keep the previously sealed public test set intact. A substring can
            # coincide with a private exclusion, which is enforced on training.
            if any(n in text for n in PRIVATE): coincidences[split]+=1
            texts.add(text)
            docs.add(doc)
            if split=="strict":
                if r["keys"] in strict: raise ValueError("Repeated strict spelling")
                strict.add(r["keys"])
            totals[split]+=1
    return texts,strict,docs,totals,coincidences


def clauses(texts,ids):
    matcher=ahocorasick.Automaton()
    for text in texts.union(PRIVATE):
        encoded="".join(chr(ids.get(c,1)) for c in text)
        if "\1" not in encoded: matcher.add_word(encoded,True)
    matcher.make_automaton()
    seen={}
    for folder in [OUT/"train",OUT/"extra/train"]:
        for p in sorted(folder.glob("*.json")):
            data=p.with_suffix(".u16.gz")
            seen[p.stem]=sha(data)
            if read(p)["sha"]!=seen[p.stem]: raise ValueError("Raw shard checksum mismatch")
            with gzip.open(data,"rb") as f:
                stream=f.read().decode("utf-16-le")
            if next(matcher.iter(stream),None) is not None:
                raise ValueError(f"Reserved or personal string in {p.stem}")
            del stream
        print("verified clause files",len(seen),flush=True)
    if len(seen)!=75: raise ValueError("Incomplete raw data")
    return seen


def alternatives(texts,keys,docs):
    checked={}
    for path in sorted((SCALE/"parts").glob("p*.tsv.gz")):
        label=path.name.split(".")[0]
        checked[label]=sha(path)
        if checked[label]!=read(path.with_name(label+".json"))["sha256"]:
            raise ValueError("Wrong candidate shard")
        with gzip.open(path,"rt") as f:
            for line in f:
                uid,ctx,k,t,_=line.rstrip("\n").split("\t",4)
                if k in keys or ctx+t in texts or uid.rsplit("/",1)[0] in docs:
                    raise ValueError(f"Training overlap in {label}")
        print("verified candidate file",label,flush=True)
    if len(checked)!=10: raise ValueError("Incomplete ranking inputs")
    return checked


def short(texts,keys,chars,part):
    path=OUT/"rank"/(part+".npy.gz")
    meta=read(OUT/"rank"/(part+".meta.json"))
    if sha(path)!=meta["sha_gz"]: raise ValueError("Wrong short shard")
    with gzip.open(path,"rb") as f:
        data=np.frombuffer(f.read(),"<i2").reshape(-1,SIZE)
    if len(data)!=meta["rows"] or np.any(data[:,2]!=1):
        raise ValueError("Invalid short group")
    idx=np.arange(len(data))
    labels=data[:,0].astype(int)
    lens=data[idx,4+labels]
    gold=data[:,START+CTX:].reshape(-1,SLOTS,WIDTH)[idx,labels]
    # Decode the stored gold rows, independently of the source filtering code.
    for tokens,k in zip(gold,lens,strict=True):
        text="".join(chars[i] for i in tokens[:k])
        if text in texts or any(w in text for w in PRIVATE) or "".join(pinyin(text)) in keys:
            raise ValueError("Unexpected reserved text in new ranking data")
    return meta["sha_gz"]


def audit(add_sentences=False):
    files=heldout_signatures()
    texts,keys,docs,counts,coincidences=held()
    print("disjoint held-out documents",counts,flush=True)
    chars=read(OUT/"vocab.json")["tokens"]
    if add_sentences:
        prior=read(OUT/"leakage.json")
        if prior["files"]!=files: raise ValueError("Held-out data changed")
        result=short(texts,keys,chars,"p12")
        save(OUT/"sentence-audit.json",dict(files=files,rank=result,reserved_texts=0,strict_spellings=0))
        print("Additional sentence audit passed",result)
        return
    ranks=alternatives(texts,keys,docs)
    ranks["p11"]=short(texts,keys,chars,"p11")
    packed=clauses(texts,{c:i for i,c in enumerate(chars)})
    save(OUT/"leakage.json",dict(files=files,totals=counts,ranks=ranks,packed=packed,docs=len(docs),
         test_exclusion_substrings=coincidences,overlapping_docs=0,overlapping_strict_rank_keys=0,
         overlapping_pretraining_substrings=0))
    print("passed",len(packed),len(ranks),len(docs),flush=True)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("--add-sentences",action="store_true")
    audit(p.parse_args().add_sentences)
