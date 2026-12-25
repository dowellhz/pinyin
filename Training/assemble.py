"""Build nested, deduplicated one-million-row shards. Consume only complete records."""
from collections import Counter
import gzip
import hashlib
import json
import os
from pathlib import Path
import random
import sys
import time

from local_names import entries
from scale_data import OLD, OUT, ROOT, number

PARTS=OUT/"parts"
M=1000000


def vocab():
    cs=dict.fromkeys(json.loads((OLD/"tokens.json").read_text()))
    for w,_ in entries(): cs.update(dict.fromkeys(w))
    freqs=Counter()
    for s in (ROOT/"Data/rime-ice.tsv").read_text().splitlines():
        if not s or s.startswith("#"): continue
        k,w,n=s.split("\t")
        if len(w)==1: freqs[w]+=int(n)
    cs.update(dict.fromkeys(w for w,_ in freqs.most_common()))
    tokens=list(cs)[:8192]
    assert all(c in tokens for w,_ in entries() for c in w)
    return tokens


def identity(row):
    _,ctx,_,word,_=row.split(b"\t",4)
    return int.from_bytes(hashlib.sha256(ctx+word).digest()[:8],"little")


def rows(files,state):
    for file in files:
        path=OUT/file.split("#",1)[0]
        while not path.exists(): time.sleep(3)
        with path.open("rb") as f:
            f.seek(state.get(file,0))
            while True:
                line=f.readline()
                if line.endswith(b"\n"):
                    state[file]=state.get(file,0)+len(line)
                    yield line
                elif path.parent==OUT or (path.parent/"complete.json").exists():
                    if line: raise ValueError("Partial row")
                    break
                else:
                    time.sleep(3)
                    f.seek(state.get(file,0))
    raise ValueError("Exhausted "+str(files))


def main(last):
    PARTS.mkdir(exist_ok=True)
    voc=PARTS/"tokens.json"
    content=json.dumps(vocab(),ensure_ascii=False)
    if voc.exists() and voc.read_text()!=content: raise ValueError("Changed vocabulary")
    voc.write_text(content)
    seen=set()
    state={}
    keys={k.encode() for _,k in entries()}
    per=3*len(entries())
    for n in range(1,last+1):
        path=PARTS/f"p{n:02}.tsv.gz"
        meta=PARTS/f"p{n:02}.json"
        if meta.exists():
            info=json.loads(meta.read_text())
            if hashlib.sha256(path.read_bytes()).hexdigest()!=info["sha256"]: raise ValueError(path)
            with gzip.open(path) as f: seen.update(map(identity,f))
            if len(seen)!=n*M: raise ValueError("Duplicate")
            state=info["state"]
            continue
        selected=[]
        counts=Counter()
        def take(category,files,count):
            if count==0: return
            pending={}
            good=set()
            for line in rows(files,state):
                x=identity(line)
                if x in seen: continue
                uid,ctx,key,target,_=line.split(b"\t",4)
                if key in keys and category!="private": continue
                if category=="contrast" and key not in good:
                    if key not in pending:
                        pending[key]=(target,line,x)
                        continue
                    old,first,y=pending[key]
                    if old==target or y in seen or count<2: continue
                    good.add(key)
                    seen.add(y)
                    selected.append(first)
                    count-=1
                    counts[category]+=1
                seen.add(x)
                selected.append(line)
                count-=1
                counts[category]+=1
                if count==0: break
            print(n,category,counts[category],flush=True)
        take("private",["private.tsv"],per)
        take("entity",["named.tsv"],50000-per)
        take("contrast",["dialog/contrast.tsv","dialog/contrast.tsv#regroup"],150000)
        take("chat",["dialog/chat.tsv","reserve.tsv","dialog/contrast.tsv#unused"],400000)
        take("web",["web-start/web.tsv","web-rest/web.tsv"],300000)
        synthetic=50000 if n==1 else 7500
        take("term",["terms.tsv"],synthetic)
        take("domain",["web-start/domain.tsv","web-rest/domain.tsv"],100000-synthetic)
        if len(selected)!=M or len(seen)!=n*M: raise ValueError("Incorrect count")
        tmp=path.with_suffix(".tmp")
        with tmp.open("wb") as raw,gzip.GzipFile("",mode="wb",fileobj=raw,mtime=0,compresslevel=1) as f:
            f.writelines(selected)
        tmp.replace(path)
        info=dict(counts=counts,state=state,sha256=hashlib.sha256(path.read_bytes()).hexdigest())
        tmp.write_text(json.dumps(info))
        tmp.replace(meta)
        print(n,info["sha256"],flush=True)


if __name__=="__main__": main(int(sys.argv[1]))
