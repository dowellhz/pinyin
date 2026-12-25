"""Choose difficult training-only pairs without consulting which answer appeared."""
from collections import Counter
import random
import numpy as np
from .common import *
from .score import load


def select():
    records,base,student,combo=load("sample")
    freq=read(NEW/"frequencies.json")
    rng=random.Random(SEED+1)
    groups={"split":[],"close":[],"check":[]}
    for i,r in enumerate(records):
        k=r["keys"]
        assert not unseen(k)
        opts=r["choices"]
        order=[int(j) for j in (-combo[i,:len(opts)]).argsort() if opts[j] in freq[k]]
        if len(order)<2: continue
        a,b=order[:2]
        if a!=combo[i].argmax(): continue
        margin=float(combo[i,a]-combo[i,b])
        split=(base[i,a]-base[i,b])*(student[i,a]-student[i,b])<0
        if split and margin<=1.9: cat="split"
        elif margin<=1.6: cat="close"
        elif margin<=4.3: cat="check"
        else: continue
        words=[opts[a],opts[b]]
        if min(freq[k][w] for w in words)<6: continue
        rng.shuffle(words)
        groups[cat].append((i,k,r["context"],words))
    print({k:len(v) for k,v in groups.items()})
    counts=Counter()
    seen=set()
    tasks=[]
    for cat,n in [("split",480),("close",400),("check",120)]:
        rng.shuffle(groups[cat])
        picked=0
        for i,k,ctx,words in groups[cat]:
            signature=(k,ctx[-4:])
            if signature in seen or counts[k]>=4 or ctx in words: continue
            seen.add(signature)
            counts[k]+=1
            tasks.append((i,k,ctx,words,cat))
            picked+=1
            if picked==n: break
        print(cat,picked)
    rng.shuffle(tasks)
    # Include 40 orientation-reversed controls in the review form. Training uses each ID once.
    controls=[(i,k,ctx,list(reversed(ab)),cat) for i,k,ctx,ab,cat in rng.sample(tasks[:450],40)]
    for task in controls: tasks.insert(rng.randrange(600,len(tasks)+1),task)
    print("keys",len(counts),"tasks",len(tasks))
    path=NEW/"review.tsv"
    with path.open("x") as f:
        for j,(_,k,ctx,words,_) in enumerate(tasks):
            print(j+1,ctx,*words,sep="\t",file=f)
    save(NEW/"private-map.json",dict(index=[t[0] for t in tasks],kind=[t[-1] for t in tasks],
                                    review=sha(path),source=sha(NEW/"sample.jsonl")))
    print(sha(path))


if __name__=="__main__": select()
