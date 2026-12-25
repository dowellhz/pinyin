"""Development-only stress test for ambiguous final characters of multi-word phrases."""
from __future__ import annotations

import argparse
from collections import Counter
import itertools
import json
import math
from pathlib import Path
import random
import re
import subprocess

from .data import (OUT, ROOT, SRC, SOURCES, CHAT, SHA, PERSONAL, NOISE, CUT, CONVERT, PRIVATE,
                   documents, pinyin, dump, rows, number, save, sha, read)
from .extension import extra_holdout
from .sentence_train import BINARY, WORDS
from .sentences import apply
from .short_train import blocked

FILE=OUT/"compounds.jsonl"
SPEC=OUT/"compounds.json"
SEED=870596
SPLITS=("explore","confirm")


def candidates(src,docs,texts,keys):
    rng=random.Random(SEED)
    full=re.compile("[一-鿿]{3,10}")
    for uid,raw in documents(src,*SOURCES[src]):
        doc=src+"/"+uid
        if doc in docs: continue
        parts=[s.replace(" ","") for s in json.loads(raw)] if src=="chat" else [raw]
        options=[]
        for part in parts:
            for segment in CUT.split(part):
                clause=segment.strip(" “”“”‘’（）《》")
                if full.fullmatch(clause) and not PERSONAL.search(clause) and not NOISE.search(clause):
                    options.append(clause)
        rng.shuffle(options)
        used=0
        for clause in options:
            word=CONVERT.convert(clause)
            if not full.fullmatch(word) or word in texts or any(s in word for s in PRIVATE): continue
            key="".join(pinyin(word))
            if key in keys or not re.fullmatch("[a-z]{1,63}",key): continue
            keys.add(key)
            texts.add(word)
            yield dict(id=doc+"/compound",keys=key,target=word,context="",
                       split=SPLITS[number(doc)%2])
            used+=1
            if used>=4: break


def generate():
    if FILE.exists() or SPEC.exists(): raise FileExistsError(FILE)
    if sha(SRC/"chat.gz")!=CHAT or sha(SRC/"web.parquet")!=SHA: raise ValueError("Source changed")
    _,docs,texts=extra_holdout()
    extra,keys=blocked()
    texts.update(extra)
    for r in rows(OUT/"short-dev.jsonl"): docs.add(r["id"].rsplit("/",1)[0])
    for line in (ROOT/"Tests/RankingCases.tsv").read_text().splitlines():
        if line and not line.startswith("#"): keys.add(line.split("\t")[2])
    digest=sha(BINARY)
    selected=[]
    counts=Counter()
    for src in SOURCES:
        data=itertools.islice(candidates(src,docs,texts,keys),250000)
        for i,batch in enumerate(itertools.batched(data,4096)):
            payload="".join(r["keys"]+"\n" for r in batch)
            out=subprocess.run([BINARY,WORDS,"--boundaries"],input=payload,capture_output=True,text=True,check=True)
            for r,value in zip(batch,out.stdout.splitlines(),strict=True):
                counts[src]+=1
                if value=="1":
                    selected.append(r)
                    counts[src+"_"+r["split"]]+=1
                elif value: raise ValueError("Invalid selection flag")
            if i%10==0: print(dict(counts),flush=True)
    if sha(BINARY)!=digest or not selected: raise RuntimeError("Bad collection")
    dump(FILE,selected)
    save(SPEC,dict(sha=sha(FILE),rows=len(selected),seed=SEED,counts=counts,
                   binary=digest,dictionary=sha(WORDS)))
    print(dict(counts),len(selected),flush=True)


def evaluate(items,details,rule):
    """Change only the decision to promote. The original winner is retained for inspection."""
    report=Counter()
    for r,t in zip(items,details,strict=True):
        good=r["target"]
        first=t["base"][0]
        pick=t["out"][0]
        correct=pick==good
        report.update(rows=1,base=int(first==good),before=int(correct))
        if (pick!=first and pick[:-1]==first[:-1] and pick not in t["base"] and
                pick in t["pool"] and t["cut"]+1<len(first)):
            # Direct dictionary alternatives precede all cross-boundary candidates.
            best=max(t["scores"])
            mass=sum(math.exp((s-best)*len(first)) for s in t["scores"])
            ambiguous=mass>=2.
            weak=best<-6.
            proposed={"always":True,"uncertain":ambiguous,"weak":weak,"both":ambiguous and weak}
            if proposed[rule]:
                report.update(changed=1,protected=int(first==good),lost=int(correct))
                pick=first
        report["after"]+=int(pick==good)
    return dict(report)


def diagnostic(model,split,name):
    info=read(SPEC)
    if info["sha"]!=sha(FILE) or info["dictionary"]!=sha(WORDS):
        raise ValueError("Diagnostic changed")
    dest=OUT/name
    dest.mkdir(parents=True,exist_ok=True)
    result=dest/("boundary-"+split+".json")
    if result.exists(): raise FileExistsError(result)
    items=[r for r in rows(FILE) if r["split"]==split]
    details=apply(model,items)
    # The joint condition had the largest mean benefit on the three exploratory
    # development runs. Evaluate just that one condition on new documents.
    rules=("always","uncertain","weak","both") if split=="explore" else ("both",)
    stats={k:evaluate(items,details,k) for k in rules}
    save(result,dict(stats=stats,binary=sha(BINARY),sample=info["sha"],model=sha(model/"model.json")))
    print(name,split,stats,flush=True)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("split",choices=("generate",*SPLITS))
    p.add_argument("--model",type=Path)
    p.add_argument("--name")
    a=p.parse_args()
    if a.split=="generate": generate()
    elif a.model and a.name: diagnostic(a.model,a.split,a.name)
    else: p.error("Specify --name and --model for replay")
