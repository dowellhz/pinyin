"""Prepare train-only Han clauses. Block reserved evaluation texts including substrings."""
from __future__ import annotations
import argparse
import time
import opencc
import ahocorasick
import xxhash
from .data import *

RUN=re.compile(r"[一-鿿]{4,}")
BAD=re.compile(PERSONAL.pattern+"|"+NOISE.pattern+"|二维码|在线咨询|注册账号|添加好友|手机号|在线客服|免费咨询|加好友|成人视频|博彩|彩票|手机号|电子邮箱|点击关注|分享链接|在线阅读|原创文章|本网|联系地址|开元棋牌|责任编辑|客服热线|相关阅读|来源于网络|有奖转发|全文阅读|下载链接|免费注册|咨询热线|未经许可|原标题|相关推荐")
LIMIT=32
TARGET=20000000


def transforms():
    vocab=read(OUT/"vocab.json")["tokens"]
    ids={t:i for i,t in enumerate(vocab)}
    mapping={ord(c):ids.get(c,1) for c in (chr(j) for j in range(0x4e00,0xa000))}
    # A one-codepoint traditional-to-simplified pass. No character expansion.
    table={}
    path=Path(opencc.__file__).parent/"dictionary/TSCharacters.txt"
    for line in path.read_text().splitlines():
        if not line or line.startswith("#"): continue
        a,bs=line.split("\t")
        b=bs.split()[0]
        if len(a)==len(b)==1 and "一"<=b<="鿿" and a!=b: table[ord(a)]=b
    return mapping,table


def filter_set():
    texts,docs=prior()
    assert sha(OUT/"general.jsonl")==read(OUT/"holdout.json")["sha"]
    for r in rows(OUT/"general.jsonl"):
        docs.add(r["id"].rsplit("/",1)[0])
        texts.add(r["context"]+r["target"])
    auto=ahocorasick.Automaton()
    for s in texts:
        if len(s)>=5: auto.add_word(s,True)
    for s in PRIVATE: auto.add_word(s,True)
    auto.make_automaton()
    return auto,docs,texts


def raw_docs(source):
    if source=="chat":
        assert sha(SRC/"chat.gz")==CHAT
        with gzip.open(SRC/"chat.gz","rb") as f:
            for sid,line in enumerate(f):
                if sid>=SOURCES[source][0]: break
                yield "chat/"+str(sid),str.join("。",json.loads(line)).replace(" ","")
    else:
        assert sha(SRC/"web.parquet")==SHA
        for sid,text in documents("web",0,SOURCES[source][0]):
            yield "web/"+sid,text


def main(source,maxshards):
    dest=OUT/"train"
    dest.mkdir(exist_ok=True)
    auto,docs,texts=filter_set()
    mapping,table=transforms()
    # Direct-address fingerprint set; collisions only discard rows.
    bitmap=bytearray(1<<28)
    count=Counter()
    start=time.monotonic()
    buffer=bytearray()
    letters=seqs=0
    shard=0
    lastdoc=""
    def flush():
        nonlocal buffer,letters,seqs,shard
        if not seqs: return
        shard+=1
        path=dest/f"{source}{shard:02}.u16.gz"
        if path.exists(): raise FileExistsError(path)
        temp=path.with_suffix(".tmp")
        # Little-endian uint16. Each entry is BOS, characters, EOS. No cross-clause attention.
        with temp.open("wb") as raw,gzip.GzipFile("",mode="wb",fileobj=raw,mtime=0,compresslevel=1) as f:
            f.write(buffer)
        temp.replace(path)
        save(path.with_name(f"{source}{shard:02}.json"),dict(sha=sha(path),chars=letters,
             tokens=letters+seqs,rows=seqs,source=source,until=lastdoc,vocab=sha(OUT/"vocab.json")))
        print(source,shard,letters,seqs,round(time.monotonic()-start,2),flush=True)
        buffer=bytearray()
        letters=seqs=0
    for doc,text in raw_docs(source):
        if doc in docs: continue
        lastdoc=doc
        # Limit each web source. Ignore names/numbers and repetitive promotional boilerplate.
        used=0
        for raw in RUN.findall(text[:2600]):
            s=raw.translate(table)
            if BAD.search(s) or s in texts or next(auto.iter(s),None) is not None: continue
            if len(s)>LIMIT: s=s[:LIMIT]
            h=xxhash.xxh3_64_intdigest(s)
            byte=(h>>3)&((1<<28)-1)
            bit=1<<(h&7)
            if bitmap[byte]&bit: continue
            bitmap[byte]|=bit
            seq=s.translate(mapping)
            if "\x01" in seq: continue
            buffer.extend(("\x02"+seq+"\x03").encode("utf-16-le"))
            letters+=len(seq)
            seqs+=1
            used+=len(seq)
            if letters>=TARGET:
                flush()
                if shard>=maxshards: return
            if used>=800: break
    flush()


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("source",choices=["chat","web"])
    p.add_argument("maxshards",type=int)
    a=p.parse_args()
    main(a.source,a.maxshards)
