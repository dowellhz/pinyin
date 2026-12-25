"""Prepare genuinely additional dialogue and web clauses for both widths."""
from __future__ import annotations
import argparse
import array
import time
from pathlib import Path
import re
import gzip
import json

import ahocorasick
import xxhash

from .data import OUT,SRC,ROOT,PRIVATE,CHAT,PERSONAL,rows,save,read,sha
from .fetch_extension import HASH, DEST
from .preprocess import transforms,filter_set,RUN,BAD,TARGET,LIMIT

CHAT_LARGE="0eaf3b39e1f54c414c3c75a8319f89c8a98b4bc6f91913b051a0b849e7d3326f"
EXT=OUT/"extra"
BITS=(1<<30)-1
SEEN=EXT/"base-bitmap"
# Match calls to action and ad copy more precisely. Ordinary UI vocabulary is useful.
REVISED=re.compile(BAD.pattern.replace("|点击|",
    "|点击(?:关注|这里|此处|领取|详情|咨询|下载|报名|购买|链接|广告|查看全文|下方|阅读原文|免费)|"))
assert not REVISED.search("在菜单中点击设置") and REVISED.search("请点击领取")


def mark(bits,s):
    h=xxhash.xxh3_64_intdigest(s)
    x=h&BITS
    y=(h>>32)&BITS
    a,b=1<<(x&7),1<<(y&7)
    x>>=3
    y>>=3
    if bits[x]&a and bits[y]&b: return False
    bits[x]|=a
    bits[y]|=b
    return True


def prepare_bitmap():
    EXT.mkdir(parents=True,exist_ok=True)
    bits=bytearray((BITS+1)//8)
    hashes={}
    for p in sorted((OUT/"train").glob("*.json")):
        path=p.with_suffix(".u16.gz")
        hashes[path.name]=sha(path)
        if hashes[path.name]!=read(p)["sha"]: raise ValueError(path)
        with gzip.open(path,"rb") as f:
            for clause in f.read().decode("utf-16-le").split("\3"):
                if clause: mark(bits,clause[1:])
        print("seeded",p.stem,flush=True)
    if len(hashes)!=39: raise ValueError("Missing source shards")
    SEEN.write_bytes(bits)
    save(EXT/"base-bitmap.json",dict(sha=sha(SEEN),input_hashes=hashes))


def extra_holdout():
    tree,docs,texts=filter_set()
    # Add the independent spelling benchmark established after the initial run.
    for key,item in read(OUT/"strict.json").items():
        file=OUT/(key+".jsonl")
        if sha(file)!=item["sha"]: raise ValueError(file)
        for row in rows(file):
            texts.add(row["context"]+row["target"])
            docs.add(row["id"].rsplit("/",1)[0])
    for line in (ROOT/"Tests/RankingCases.tsv").read_text().splitlines():
        if not line or line.startswith("#"): continue
        group,ctx,key,target=line.split("\t")
        texts.add(target)
        if ctx!="-": texts.add(ctx+target)
    if (OUT/"short-dev.jsonl").exists():
        for r in rows(OUT/"short-dev.jsonl"):
            texts.add(r["target"])
    # In this pass also reject any longer text containing a four-character example.
    tree=ahocorasick.Automaton()
    for s in texts:
        if len(s)>=4: tree.add_word(s,True)
    for s in PRIVATE: tree.add_word(s,True)
    tree.make_automaton()
    return tree,docs,texts


def normalized(raw):
    return "\n".join(json.loads(raw)).replace(" ","")


def dialogue(tree):
    source=SRC/"chat-large.gz"
    if sha(source)!=CHAT_LARGE or sha(SRC/"chat.gz")!=CHAT: raise ValueError("Corrupt dialogue")
    with gzip.open(SRC/"chat.gz","rb") as f:
        base={xxhash.xxh3_64_intdigest(normalized(line)) for line in f}
    print("dialogues in first source",len(base),flush=True)
    held=duplicates=0
    with gzip.open(source,"rb") as f:
        for i,line in enumerate(f):
            text=normalized(line)
            if xxhash.xxh3_64_intdigest(text) in base:
                duplicates+=1
                continue
            if PERSONAL.search(text) or next(tree.iter(text),None) is not None:
                held+=1
                continue
            yield "extra-chat/"+str(i),text
    print("base excluded",duplicates,"protected text",held,flush=True)


def web():
    import pyarrow.parquet as pq
    if sha(DEST)!=HASH: raise ValueError("Corrupt web data")
    pf=pq.ParquetFile(DEST)
    keys=["id","text","language","language_score","minhash_cluster_size"]
    for batch in pf.iter_batches(columns=keys,batch_size=512,use_threads=False):
        for doc in batch.to_pylist():
            if doc["language"]!="cmn" or doc["language_score"]<.90 or doc["minhash_cluster_size"]>10: continue
            yield "web/"+doc["id"],doc["text"]


def prepare(source,maxshards):
    tree,docs,texts=extra_holdout()
    ids,table=transforms()
    if sha(SEEN)!=read(EXT/"base-bitmap.json")["sha"]: raise ValueError("Bad filter")
    bits=bytearray(SEEN.read_bytes())
    dest=EXT/"train"
    dest.mkdir(exist_ok=True)
    n=chars=count=restored=0
    buf=bytearray()
    start=time.monotonic()

    def flush():
        nonlocal n,chars,count,restored,buf
        if not count: return
        n+=1
        stem=f"{source}{n:02}"
        file=dest/(stem+".u16.gz")
        if file.exists(): raise FileExistsError(file)
        tmp=dest/(stem+".pending")
        with tmp.open("wb") as raw,gzip.GzipFile("",mode="wb",fileobj=raw,compresslevel=1,mtime=0) as f:
            f.write(buf)
        tmp.replace(file)
        meta=dict(sha=sha(file),vocab=sha(OUT/"vocab.json"),chars=chars,rows=count,tokens=chars+count,
                  source=source,restored=restored)
        save(dest/(stem+".json"),meta)
        print(stem,count,chars,restored,round(time.monotonic()-start,1),flush=True)
        buf=bytearray()
        count=chars=restored=0

    for doc,raw in dialogue(tree) if source=="talk" else web():
        if doc in docs: continue
        used=0
        for frag in RUN.findall(raw[:2600]):
            text=frag.translate(table)
            if REVISED.search(text) or text in texts or next(tree.iter(text),None) is not None: continue
            text=text[:LIMIT]
            seq=text.translate(ids)
            if "\x01" in seq or not mark(bits,seq): continue
            if BAD.search(text): restored+=1
            buf.extend(("\2"+seq+"\3").encode("utf-16-le"))
            chars+=len(seq)
            used+=len(seq)
            count+=1
            if chars>=TARGET:
                flush()
                if n>=maxshards: return
            if used>=800: break
    flush()


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("mode",choices=["prepare","talk","more"])
    p.add_argument("--max",type=int,default=32)
    a=p.parse_args()
    if a.mode=="prepare": prepare_bitmap()
    else: prepare(a.mode,a.max)
