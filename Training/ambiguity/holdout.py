"""Independent, document-disjoint continuation benchmark. No examples from prior test sets."""
from collections import Counter,defaultdict
import gzip
import random
from scale_data import (documents,exclusions,OUT as OLD_SCALE,OLD,NOISE,CUT,PERSONAL,CLEAN,
                        SRC,CHAT,SHA,CONVERT,pinyin,pools)
from .common import *


def cid(ctx,k):
    return number(ctx[-WIDTH:]+"/"+k)


def old_items():
    forbidden,keys,docs=exclusions()
    for file in ("newchat","newweb","finalchat","finalweb"):
        for line in (SCALE/file/"test.tsv").open():
            uid,ctx,k,t,*_=line.rstrip("\n").split("\t")
            docs.add(uid.rsplit("/",1)[0])
            keys.add(k)
            forbidden.add(ctx+t)
    return forbidden,keys,docs


def build():
    assert sha(SRC/"chat.gz")==CHAT and sha(SRC/"web.parquet")==SHA
    assert sha(OLD/"words.bin")==read(SCALE/"bench/manifest.json")["dictionary"]
    freq=read(NEW/"frequencies.json")
    word_to_keys=defaultdict(list)
    for k,d in freq.items():
        for word in d: word_to_keys[word].append(k)
    forbidden,keys,docs=old_items()
    pool=pools(sorted(freq))
    rng=random.Random(SEED)
    sets=defaultdict(list)
    sources=(("chat",6400000,6820506),("web",1910,1973))
    for source,first,last in sources:
        for sid,raw in documents(source,first,last):
            doc=source+"/"+sid
            if doc in docs: continue
            if source=="chat": parts=[s.replace(" ","") for s in json.loads(raw)]
            else: parts=[raw]
            options=[]
            for turn in parts:
                for i,frag in enumerate(CUT.split(turn)):
                    clause=frag.strip(" “”“”‘’（）《》")
                    if not CLEAN.fullmatch(clause) or NOISE.search(clause) or PERSONAL.search(clause): continue
                    if clause[-2:] not in word_to_keys and not any(ord(c)>0x9fff for c in clause): continue
                    text=CONVERT.convert(clause)
                    if len(text)<5 or text in forbidden: continue
                    t=text[-2:]
                    if t not in word_to_keys or t in forbidden: continue
                    ks=word_to_keys[t]
                    if len(ks)>1: k="".join(pinyin(text)[-2:])
                    else: k=ks[0]
                    if k not in ks or k in keys or t not in pool[k]: continue
                    if len(set(pool[k])&set(freq[k]))<2: continue
                    options.append((text,k))
            if options:
                sets[source].append((doc,rng.choice(options)))
        print(source,len(sets[source]),flush=True)

    # Filter complete normalized originals, document IDs and recent context + spelling.
    choices=[(doc,text,k) for group in sets.values() for doc,(text,k) in group]
    originals={number(t) for _,t,_ in choices}
    windows={cid(t[:-2],k) for _,t,k in choices}
    available={doc for doc,_,_ in choices}
    for folder in (BASE/"data-v1",OLD):
        for file in ("train","valid","test"):
            for r in rows(folder/(file+".jsonl")):
                originals.discard(number(r["context"]+r["target"]))
                windows.discard(cid(r["context"],r["keys"]))
                if folder==OLD: available.discard(r["id"].rsplit("/",1)[0])
    for shard in sorted((SCALE/"parts").glob("p*.tsv.gz")):
        with gzip.open(shard,"rt") as f:
            for line in f:
                uid,ctx,k,t,_=line.rstrip("\n").split("\t",4)
                available.discard(uid.rsplit("/",1)[0])
                originals.discard(number(ctx+t))
                if k in freq: windows.discard(cid(ctx,k))
        print(shard.name,len(available),len(windows),flush=True)
    rng.shuffle(choices)
    out={"dev":[],"eval":[]}
    counts=Counter()
    for doc,text,k in choices:
        h=number(text)
        win=cid(text[:-2],k)
        if doc not in available or h not in originals or win not in windows: continue
        originals.remove(h)
        windows.remove(win)
        split=partition(doc)
        counts[split,doc.split("/")[0],"untouched" if unseen(k) else "eligible"]+=1
        out[split].append(dict(id=doc+"/hom",context=text[:-2],keys=k,target=text[-2:],choices=pool[k]))
    manifest=dict(splits={},version="homophone-1",excluded_prior=True)
    for split,data in out.items():
        path=NEW/(split+".jsonl")
        if path.exists(): raise FileExistsError(path)
        dump(path,data)
        manifest["splits"][split]=dict(rows=len(data),sha=sha(path))
    print(counts,flush=True)
    save(NEW/"holdout.json",manifest)


if __name__=="__main__": build()
