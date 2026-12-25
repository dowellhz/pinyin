"""Index naturally occurring two-character homophone alternatives using only v3 train."""
from collections import Counter,defaultdict
import gzip
import random
from .common import *


def candidates():
    rng=random.Random(SEED)
    lex=lexical()
    caps=150
    bucket=defaultdict(list)
    count=Counter()
    natural=Counter()
    for shard in sorted((SCALE/"parts").glob("p*.tsv.gz")):
        if sha(shard)!=read(shard.with_name(shard.name[:3]+".json"))["sha256"]: raise ValueError(shard)
        with gzip.open(shard,"rt") as f:
            for line in f:
                uid,ctx,k,t,tail=line.rstrip("\n").split("\t",4)
                if k not in lex or t not in lex[k] or not uid.startswith(("chat/","web/")): continue
                natural[k,t]+=1
                if len(ctx)<3 or len(t)!=2: continue
                g=k,t
                count[g]+=1
                i=count[g]-1 if count[g]<=caps else rng.randrange(count[g])
                if i>=caps: continue
                rec=dict(id=uid,context=ctx,keys=k,target=t,choices=tail.split("\t"))
                if i<len(bucket[g]): bucket[g][i]=rec
                else: bucket[g].append(rec)
        print(shard.name,len(count),sum(count.values()),flush=True)
    common={k:{w:natural[k,w] for w in sorted(ws) if natural[k,w]>=4} for k,ws in lex.items()}
    common={k:d for k,d in common.items() if len(d)>=2}
    save(NEW/"frequencies.json",common)
    # The private names and evaluation keys were already removed by assemble.py.
    # Keep some rare targets and high-frequency competitors in every family.
    pool=[]
    for (k,t),group in sorted(bucket.items()):
        if k not in common or t not in common[k] or unseen(k): continue
        for rec in group:
            opt=rec["choices"]
            if len(set(opt)&set(common[k]))<2: continue
            pool.append(rec)
    print("families",len(common),"train",len(set(r["keys"] for r in pool)),"pool",len(pool))
    rng.shuffle(pool)
    dump(NEW/"natural.jsonl",pool)


if __name__=="__main__": candidates()
