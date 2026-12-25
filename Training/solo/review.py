"""Independent training-only ambiguity review. No reference-model artifacts or test texts."""
from collections import Counter, defaultdict
from pathlib import Path
import argparse
import random

import torch

from ambiguity.common import NEW, rows, dump, save, read, unseen, sha
from ambiguity.labels import read_labels, SCORE, sign, reconcile
from .training import load_model, vocabulary, fields, dense

OUT=NEW.parent/"solo"
WEIGHTS=OUT/"checkpoints/base/lm-75m.pt"
SOURCE=NEW/"natural.jsonl"
SHEET=OUT/"review.tsv"
MAP=OUT/"review-map.json"
SEED=933729


@torch.inference_mode()
def create():
    torch.set_num_threads(3)
    rng=random.Random(SEED)
    model=load_model(WEIGHTS, OUT/"vocab.json").eval()
    ids=vocabulary(OUT/"vocab.json")
    freq=read(NEW/"frequencies.json")
    # No overlap with the 50k pool for the first annotation experiment.
    tasks=[]
    groups=defaultdict(list)
    for i,r in enumerate(rows(SOURCE)):
        if i<50000: continue
        if i>=155000: break
        k,ctx=r["keys"],r["context"]
        opts=[w for w in r["choices"] if freq[k].get(w,0)>=6]
        if len(opts)<2 or unseen(k): continue
        idx=len(tasks)
        tasks.append((i,ctx,k,opts,[None]*len(opts)))
        for j,w in enumerate(opts):
            a,b=fields(ctx,w,ids)
            width=((len(a)+len(b)-2)//4+1)*4
            groups[width].append((idx,j,(a,b)))
    print("tasks",len(tasks),sum(len(v) for v in groups.values()),flush=True)
    for w,items in groups.items():
        for start in range(0,len(items),512):
            sub=items[start:start+512]
            seq,mask=dense([t[2] for t in sub],w,"cpu")
            scores=model.sparse_scores(seq,mask)
            for (idx,j,_),s in zip(sub,scores.tolist()):
                tasks[idx][4][j]=s
    pool=defaultdict(list)
    for i,ctx,k,opts,scores in tasks:
        a,b=sorted(range(len(opts)),key=lambda x:-scores[x])[:2]
        words=[opts[a],opts[b]]
        if ctx in words or max(scores)<-8: continue
        d=scores[a]-scores[b]
        if d>.4 and a!=0 and d<2.8: group="split"
        elif d<=.9: group="close"
        elif d<2.5: group="check"
        else: continue
        rng.shuffle(words)
        pool[group].append((i,k,ctx,words,group))
    chosen=[]
    keys=Counter()
    seen=set()
    for cat,n in [("split",300),("close",400),("check",100)]:
        rng.shuffle(pool[cat])
        for item in pool[cat]:
            i,k,ctx,words,kind=item
            signature=(k,ctx[-5:])
            if signature in seen or keys[k]>=2: continue
            chosen.append(item)
            seen.add(signature)
            keys[k]+=1
            n-=1
            if not n: break
        assert not n
    rng.shuffle(chosen)
    for i,k,ctx,words,kind in rng.sample(chosen[:325],40):
        chosen.insert(rng.randrange(500,len(chosen)+1),(i,k,ctx,words[::-1],kind))
    with SHEET.open("x") as f:
        for n,(_,_,ctx,words,_) in enumerate(chosen,1):
            print(n,ctx,*words,sep="\t",file=f)
    save(MAP,dict(weights=sha(WEIGHTS),source=sha(SOURCE),review=sha(SHEET),
                  items=[(t[0],t[-1]) for t in chosen],seed=SEED))
    print(sha(SHEET),len(keys))


def merge():
    labels=read_labels(Path(__file__).with_name("review-v2.tsv"),SHEET)
    data=read(MAP)
    if data["review"]!=sha(SHEET) or data["source"]!=sha(SOURCE):
        raise ValueError("Mismatched review sources")
    reviewed={}
    stats=Counter()
    for line,(idx,group),label in zip(SHEET.open(),data["items"],labels,strict=True):
        n,ctx,left,right=line.rstrip("\n").split("\t")
        val=SCORE[label]
        if idx in reviewed:
            old=reviewed[idx]
            assert (ctx,left,right)==(old["context"],old["right"],old["left"])
            inv=None if val is None else -val
            stats["pairs"]+=1
            stats["exact"]+=int(old["value"]==inv)
            stats["coarse"]+=int(sign(old["value"])==sign(inv))
            stats["opposite"]+=int(sign(old["value"]) in (-1,1) and sign(inv) in (-1,1) and old["value"]*inv<0)
            old["value"]=reconcile(old["value"],inv)
        else:
            reviewed[idx]=dict(item=int(n),context=ctx,left=left,right=right,value=val,category=group)
    results=[]
    totals=defaultdict(Counter)
    for idx,r in enumerate(rows(SOURCE)):
        if idx not in reviewed: continue
        a=reviewed[idx]
        assert not unseen(r["keys"]) and a["context"]==r["context"]
        assert all(w in r["choices"] for w in (a["left"],a["right"]))
        v=a["value"]
        grade="invalid" if v is None else "either" if not v else "clear" if abs(v)==1 else "lean"
        if r["target"] not in (a["left"],a["right"]): agree="outside"
        elif not v: agree="no_preference"
        else: agree="agree" if r["target"]==(a["left"] if v>0 else a["right"]) else "different"
        totals[grade][agree]+=1
        results.append(dict(r,**a,grade=grade,agreement=agree))
    assert len(results)==800 and stats["pairs"]==40
    dump(OUT/"labels.jsonl",sorted(results,key=lambda t:t["item"]))
    summary=dict(controls=stats,counts=totals,review=sha(SHEET),labels=sha(OUT/"labels.jsonl"),
                 distinct=len(results),keys=len({t["keys"] for t in results}))
    save(OUT/"annotations.json",summary)
    print(summary)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("--merge",action="store_true")
    if p.parse_args().merge: merge()
    else: create()
