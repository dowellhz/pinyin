"""Cold two-character diagnostics, kept separate from the held-out efficacy test."""
from pathlib import Path
import argparse
import json
import random
import re
import subprocess

import numpy as np

from .data import (OUT,ROOT,SOURCES,SRC,CHAT,SHA,PRIVATE,NOISE,PERSONAL,CUT,CONVERT,documents,pinyin,
                   rows,dump,read,save,sha)
from .extension import extra_holdout
from .measure import DEV,LIB,paired
from .sentence_train import WORDS

FILE=OUT/"pairs.jsonl"
SPEC=OUT/"pairs.json"
SEED=481732


def generate():
    if FILE.exists() or SPEC.exists(): raise FileExistsError(FILE)
    if sha(SRC/"chat.gz")!=CHAT or sha(SRC/"web.parquet")!=SHA: raise ValueError("Unexpected source")
    _,docs,_=extra_holdout()
    for part in ("short-dev","compounds"):
        for r in rows(OUT/(part+".jsonl")): docs.add(r["id"].rsplit("/",1)[0])
    banned={r["keys"] for r in rows(OUT/"strict.jsonl")}
    for line in (ROOT/"Tests/RankingCases.tsv").read_text().splitlines():
        if line and not line.startswith("#"): banned.add(line.split("\t")[2])
    results=[]
    rng=random.Random(SEED)
    pattern=re.compile("[一-鿿]{2}")
    # One natural punctuation-delimited utterance per document. A repeated
    # phrase in distinct documents contributes to its empirical frequency.
    for source,region in SOURCES.items():
        n=0
        for uid,raw in documents(source,*region):
            doc=source+"/"+uid
            if doc in docs: continue
            turns=[t.replace(" ","") for t in json.loads(raw)] if source=="chat" else [raw]
            snippets=[]
            for turn in turns:
                for item in CUT.split(turn):
                    t=item.strip(" “”“”‘’（）《》")
                    if pattern.fullmatch(t) and not NOISE.search(t) and not PERSONAL.search(t):
                        snippets.append(t)
            rng.shuffle(snippets)
            for snippet in snippets:
                text=CONVERT.convert(snippet)
                k="".join(pinyin(text))
                if (not pattern.fullmatch(text) or any(p in text for p in PRIVATE) or
                        not re.fullmatch("[a-z]{2,12}",k) or k in banned): continue
                results.append(dict(id=doc+"/two",context="",keys=k,target=text))
                docs.add(doc)
                n+=1
                break
            if n>=20000: break
        print("pairs",source,n,flush=True)
    rng.shuffle(results)
    dump(FILE,results)
    save(SPEC,dict(sha=sha(FILE),dictionary=sha(WORDS),seed=SEED,rows=len(results),
                   keys=len({r["keys"] for r in results})))


def replay(executable,model,keys):
    payload="".join("\t"+k+"\n" for k in keys)
    proc=subprocess.run([executable,WORDS,model,LIB],input=payload,text=True,capture_output=True,check=True)
    return dict(zip(keys,map(json.loads,proc.stdout.splitlines()),strict=True))


def compare(probes,before,after):
    keys=[r["keys"] for r in probes]
    # Empty first pages contribute a miss.
    def hit(result):
        return np.asarray([result[r["keys"]]["out"][:1]==[r["target"]] for r in probes])
    a,b=hit(before),hit(after)
    changed=sum(before[k]["out"][:1]!=after[k]["out"][:1] for k in keys)
    return dict(n=len(keys),changed=changed,old=int(a.sum()),new=int(b.sum()),delta=paired(b,a,np.array(keys)))


def evaluate(args):
    meta=read(SPEC)
    if meta["sha"]!=sha(FILE) or meta["dictionary"]!=sha(WORDS): raise ValueError("Diagnostic changed")
    dest=OUT/args.run
    dest.mkdir(exist_ok=False)
    corpus=list(rows(FILE))
    groups={k:[r for r in corpus if r["id"].startswith(k+"/")] for k in SOURCES}
    groups["natural"]=corpus
    for k in ("valid","strict-dev","hom-dev"):
        groups[k]=[r for r in rows(DEV[k]) if len(r["target"])==2]
    keys=sorted({r["keys"] for group in groups.values() for r in group})
    for model in args.models:
        first=replay(args.before,model,keys)
        second=replay(args.after,model,keys)
        if any(first[k]["base"]!=second[k]["base"] for k in keys):
            raise RuntimeError("Different base candidates")
        stats={k:compare(group,first,second) for k,group in groups.items()}
        save(dest/(model.name+".json"),dict(stats=stats,model=sha(model/"model.json"),
             before=sha(args.before),after=sha(args.after),sample=meta["sha"]))
        print(model.name,{k:(s["n"],s["old"],s["new"],s["delta"]["wins"],s["delta"]["losses"])
               for k,s in stats.items()},flush=True)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("run")
    p.add_argument("models",nargs="*",type=Path)
    p.add_argument("--before",type=Path)
    p.add_argument("--after",type=Path,default=OUT/"engine-native")
    a=p.parse_args()
    if a.run=="generate": generate()
    elif a.models and a.before: evaluate(a)
    else: p.error("Need both the earlier executable and model directories")
