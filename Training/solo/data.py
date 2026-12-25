"""QingPin local corpus paths and splits. Do not access reference model artifacts."""
from collections import Counter,defaultdict
import gzip
import hashlib
import json
from pathlib import Path
import random
import re
from ambiguity.common import BASE,SCALE,NEW as HOM,ROOT,number,read,rows,dump,save,sha
from scale_data import OLD,documents,pools,pinyin,CUT,CLEAN,NOISE,PERSONAL,CONVERT,exclusions,SRC,SHA,CHAT

OUT=BASE/"solo"
SEED=906619
SOURCES={"chat":(6400000,6820506),"web":(1770,1973)}
RESERVED=("newchat","newweb","finalchat","finalweb")
PRIVATE=tuple(row.split("\t")[0] for row in (SCALE/"local-names.tsv").read_text().splitlines()) if (SCALE/"local-names.tsv").exists() else ()


def prior():
    texts,keys,docs=exclusions()
    for file in RESERVED:
        with (SCALE/file/"test.tsv").open() as f:
            for line in f:
                uid,ctx,k,t,*_=line.rstrip("\n").split("\t")
                docs.add(uid.rsplit("/",1)[0])
                texts.add(ctx+t)
                keys.add(k)
    for file in (HOM/"dev.jsonl",HOM/"eval.jsonl"):
        for r in rows(file):
            docs.add(r["id"].rsplit("/",1)[0])
            texts.add(r["context"]+r["target"])
    return texts,docs


def new_samples():
    # One deterministic clause per fresh document. No conditioning on rank or recall.
    texts,docs=prior()
    seen=set()
    samples={}
    for source,(first,last) in SOURCES.items():
        rng=random.Random(SEED)
        for sid,raw in documents(source,first,last):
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
                h=number(text)
                if not CLEAN.fullmatch(text) or text in texts or h in samples or any(p in text for p in PRIVATE): continue
                n=len(text) if h%7==0 and len(text)<=10 else min(len(text)-2,2+(h//10)%5)
                key="".join(pinyin(text)[-n:])
                if not re.fullmatch("[a-z]{1,63}",key): continue
                signature=(text[:-n][-12:],key)
                if signature in seen: continue
                seen.add(signature)
                samples[h]=dict(id=doc+"/solo",context=text[:-n],target=text[-n:],keys=key)
                break
            if len(samples)>=(35000 if source=="chat" else 135000): break
        print("available",source,Counter(r["id"].split("/")[0] for r in samples.values()),flush=True)
    originals=set(samples)
    available={r["id"].rsplit("/",1)[0] for r in samples.values()}
    for folder in (BASE/"data-v1",OLD):
        for r in rows(folder/"train.jsonl"):
            originals.discard(number(r["context"]+r["target"]))
            available.discard(r["id"].rsplit("/",1)[0])
    for shard in sorted((SCALE/"parts").glob("p*.tsv.gz")):
        with gzip.open(shard,"rt") as f:
            for line in f:
                uid,ctx,k,t,_=line.rstrip("\n").split("\t",4)
                originals.discard(number(ctx+t))
                available.discard(uid.rsplit("/",1)[0])
    groups=defaultdict(list)
    for h,r in samples.items():
        if h not in originals or r["id"].rsplit("/",1)[0] not in available: continue
        groups[r["id"].split("/")[0]].append(r)
    print("retained",[(k,len(v)) for k,v in groups.items()],flush=True)
    n=min(15000,len(groups["chat"]),len(groups["web"]))
    assert n>=3000
    rng=random.Random(SEED)
    chosen=[]
    for source in ("chat","web"): chosen.extend(rng.sample(groups[source],n))
    rng.shuffle(chosen)
    cache=pools(dict.fromkeys(r["keys"] for r in chosen))
    for r in chosen: r["choices"]=cache[r["keys"]]
    path=OUT/"general.jsonl"
    if path.exists(): raise FileExistsError(path)
    dump(path,chosen)
    save(OUT/"holdout.json",dict(total=len(chosen),sha=sha(path),seed=SEED,each=n))
    print(len(chosen),sha(path))


if __name__=="__main__": new_samples()
