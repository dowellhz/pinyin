"""Interpret assistant labels. Blind review contains neither gold nor rank/score features."""
from collections import Counter,defaultdict
from pathlib import Path
import argparse
from .common import *

SCORE={"A":1.0,"a":.5,"=":0.,"b":-.5,"B":-1.,"-":None}


def read_labels(filename,path):
    annotations=[]
    signature=""
    for line in Path(filename).read_text().splitlines():
        if line.startswith("# Blind review SHA256 "): signature=line.split()[-1]
        if not line or line.startswith("#"): continue
        start,labels=line.split("\t")
        if int(start)!=len(annotations)+1 or len(labels)!=10 or set(labels)-set(SCORE):
            raise ValueError(line)
        annotations.extend(labels)
    if sha(path)!=signature: raise ValueError("Review order or content changed")
    return annotations


def sign(x):
    return "skip" if x is None else int(x>0)-int(x<0)


def reconcile(a,b):
    # A disagreement must never give a spuriously stronger label.
    if a is None or b is None: return None
    if sign(a)!=sign(b): return 0.
    return a if abs(a)<=abs(b) else b


def annotated():
    path=NEW/"review.tsv"
    data=read(NEW/"private-map.json")
    labels=read_labels(Path(__file__).with_name("review-v1.tsv"),path)
    if data["review"]!=sha(path) or data["source"]!=sha(NEW/"sample.jsonl"): raise ValueError("Mismatched source")
    seen={}
    stats=Counter()
    for line,idx,kind,label in zip(path.open(),data["index"],data["kind"],labels,strict=True):
        n,ctx,left,right=line.rstrip("\n").split("\t")
        if label!=labels[int(n)-1]: raise ValueError(n)
        val=SCORE[label]
        if idx in seen:
            old=seen[idx]
            assert (ctx,left,right)==(old["context"],old["right"],old["left"])
            inv=None if val is None else -val
            stats["pairs"]+=1
            stats["exact"]+=int(old["value"]==inv)
            stats["coarse"]+=int(sign(old["value"])==sign(inv))
            stats["opposite"]+=int(sign(old["value"]) in (-1,1) and sign(inv) in (-1,1) and old["value"]*inv<0)
            old["value"]=reconcile(old["value"],inv)
            old["repeat"]=int(n)
        else:
            seen[idx]=dict(item=int(n),context=ctx,left=left,right=right,value=val,category=kind)
    return seen,stats


def merge():
    reviewed,stats=annotated()
    print(dict(stats))
    results=[]
    totals=defaultdict(Counter)
    target=[]
    for i,r in enumerate(rows(NEW/"sample.jsonl")):
        if i not in reviewed: continue
        a=reviewed[i]
        assert r["context"]==a["context"] and a["left"] in r["choices"] and a["right"] in r["choices"]
        assert not unseen(r["keys"])
        v=a["value"]
        grade="invalid" if v is None else "either" if not v else "clear" if abs(v)==1 else "lean"
        g=r["target"]
        if g not in (a["left"],a["right"]): agree="outside"
        elif not v: agree="no_preference"
        else: agree="agree" if g==(a["left"] if v>0 else a["right"]) else "different"
        totals[grade][agree]+=1
        results.append(dict(**r,**{k:x for k,x in a.items() if k!="context"},grade=grade,agreement=agree))
    assert len(results)==len(reviewed)
    dump(NEW/"labels.jsonl",sorted(results,key=lambda t:t["item"]))
    print(dict(totals))
    save(NEW/"annotations.json",dict(controls=stats,counts=totals,review=sha(NEW/"review.tsv"),
          labels=sha(NEW/"labels.jsonl"),distinct=len(results),keys=len({t["keys"] for t in results})))


if __name__=="__main__": merge()
