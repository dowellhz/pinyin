"""Generate disjoint, auditable ranking examples for the 10M scaling study."""
import argparse
from collections import Counter, deque
from concurrent.futures import ProcessPoolExecutor
from contextlib import ExitStack
from functools import lru_cache
import gzip
from itertools import batched
import json
from pathlib import Path
import re
import subprocess
import time

from corpus import CLEAN, CUT, NOISE, CHAT, decode_line, digest, WEB, FOOTER, WEB_GROUPS
from prepare import ROOT, CONVERT, excluded, lazy_pinyin, number
from fetch_full_web import SHA

BASE=ROOT/"build/qp-train"
SRC=BASE/"sources"
OLD=BASE/"data-v2"
OUT=BASE/"scale"
EXTRA=["build/regression/history/history.tsv","build/regression/validation/validation.tsv"]
TECH=re.compile(
    "算法|编程|编译|代码|程序|开发者|开发工具|架构|引擎|人工智能|深度学习|机器学习|神经网络|"
    "大模型|显存|显卡|算力|芯片|处理器|硬盘|接口|操作系统|开源|软件|硬件|缓存|内存|数据|"
    "网络|互联网|电脑|计算机|科技|云端|服务器|客户端|手机|应用程序|安卓|电子|数字化|"
    "自动化|机器人|电池|能源|传感器|智能|技术|设备|信息化|科学|实验|研究|制造|工程|"
    "金融|投资|融资|资本|交易|基金|股价|股票|银行|证券|保险|债券|财务|利率|风险|营收|收益|"
    "利润|房地产|财报|支付|贷款|货币|资产|净值|经济|税收|企业|公司|行业|产业|市场|"
    "医学|医疗|治疗|疾病|患者|诊断|药物|细胞|临床|肿瘤|病毒|生物|法律|法院|合同|律师")
PERSONAL=re.compile("身份证|住址|家庭地址|车牌|联系我|联系电话|手机号|加微|加群|学号|银行卡|密码|验证码|微信号")
TARGETS={"chat":4100000,"contrast":2600000,"web":3100000,"domain":1050000}


def exclusions():
    banned,keys=excluded(EXTRA)
    docs=set()
    for folder in (BASE/"data-v1", OLD):
        for split in ("valid","test"):
            for line in (folder/(split+".jsonl")).open():
                row=json.loads(line)
                banned.update((row["target"],row["context"]+row["target"]))
                keys.add(row["keys"])
                if folder==OLD:
                    docs.add(row["id"].rsplit("/",1)[0])
    return banned,keys,docs


def documents(source,first,last):
    if source=="chat":
        with gzip.open(SRC/"chat.gz","rb") as f:
            for i,line in enumerate(f):
                if i>=last: break
                if i>=first: yield str(i),line
    else:
        import pyarrow.parquet as pq
        if last<=WEB_GROUPS:
            import pyarrow as pa
            md=pq.read_metadata(pa.BufferReader(b"PAR1"+(SRC/"web.footer").read_bytes()))
            file=pq.ParquetFile(SRC/"web.prefix",metadata=md)
        else:
            file=pq.ParquetFile(SRC/"web.parquet")
        for batch in file.iter_batches(row_groups=range(first,last),batch_size=256,
                    columns=["id","text","language","language_score","minhash_cluster_size"],use_threads=False):
            for r in batch.to_pylist():
                if r["language"]=="cmn" and r["language_score"]>=.90 and r["minhash_cluster_size"]<=10:
                    yield r["id"],r["text"][:4000]


@lru_cache(maxsize=50000)
def pinyin(text):
    return tuple(lazy_pinyin(text))


def prepare(source,sid,raw,mode,prefix=False):
    if source=="chat":
        parts=[part.replace(" ","") for part in json.loads(raw)]
    else:
        parts=[raw]
    options=[]
    for turn in parts:
        for item in CUT.split(turn):
            clause=item.strip(" “”“”‘’（）《》")
            if CLEAN.fullmatch(clause) and not NOISE.search(clause) and not PERSONAL.search(clause):
                options.append(clause)
    if not options: return
    offset=number("v3/"+sid)%len(options)
    options=options[offset:]+options[:offset]
    themed=source=="web" and not prefix and len(set(TECH.findall(raw[:2200])))>=4
    limit=1 if mode=="test" else (4 if source=="chat" else (14 if prefix else 16))
    count=0
    for i,clause in enumerate(options):
        text=CONVERT.convert(clause)
        if not CLEAN.fullmatch(text): continue
        h=number("scale/"+text)
        kind=source
        if source=="web" and (TECH.search(text) or (themed and h%3==0)):
            kind="domain"
        if source=="chat" and h%10<4 and mode!="test":
            kind="contrast"
            n=1 if (h//10)%5==0 else 2
        else:
            n=len(text) if h%7==0 and len(text)<=10 else min(len(text)-2,2+(h//10)%5)
        if mode=="general" and kind!=source: continue
        if mode=="domain" and kind!="domain": continue
        if mode=="contrast" and kind!="contrast": continue
        parts=pinyin(text)
        if len(parts)!=len(text): continue
        key="".join(parts[-n:])
        if not re.fullmatch("[a-z]{1,63}",key): continue
        if (number("keys/"+key)%100<10)!=(mode=="test"): continue
        yield kind,sid,i,text[:-n],key,text[-n:],"".join(parts)
        count+=1
        if count>=limit: break


def pools(keys):
    result=subprocess.run([OLD/"pool",OLD/"words.bin"],text=True,input="".join(k+"\n" for k in keys),
                          stdout=subprocess.PIPE,check=True)
    return {key:decode_line(key,line) for key,line in zip(keys,result.stdout.splitlines(),strict=True)}


def process(group):
    source,docs,mode,prefix=group
    rows=[r for sid,raw in docs for r in prepare(source,sid,raw,mode,prefix)]
    if not rows: return []
    choices=pools(dict.fromkeys(r[4] for r in rows))
    return [(*r,choices[r[4]]) for r in rows if mode=="test" or
            (r[5] in choices[r[4]] and len(choices[r[4]])>=2)]


def stream(a):
    source=a.source
    size=1200 if source=="chat" else 160
    q=deque()
    with ProcessPoolExecutor(a.jobs) as pool:
        for docs in batched(documents(source,a.start,a.end),size):
            q.append(pool.submit(process,(source,docs,a.mode,a.source=="web" and a.end<=WEB_GROUPS)))
            if len(q)>=2*a.jobs:
                yield q.popleft().result()
        for future in q: yield future.result()


def collect(a):
    if digest(OLD/"words.bin")!=json.loads((OLD/"manifest.json").read_text())["dictionary"]:
        raise ValueError("Public dictionary mismatch")
    if a.source=="chat":
        if digest(SRC/"chat.gz")!=CHAT: raise ValueError("Unknown chat dump")
    elif a.end<=WEB_GROUPS:
        if digest(SRC/"web.prefix")!=WEB or digest(SRC/"web.footer")!=FOOTER:
            raise ValueError("Unknown web sample")
    elif digest(SRC/"web.parquet")!=SHA:
        raise ValueError("Unknown web dump")
    banned,keys,docs=exclusions()
    seen=set()
    counts=Counter()
    started=time.monotonic()
    dest=OUT/a.name
    dest.mkdir(exist_ok=False)
    with ExitStack() as stack:
        files={k:stack.enter_context((dest/(k+".tsv")).open("w",buffering=1024*256))
               for k in (("test",) if a.mode=="test" else
                         (("chat","contrast") if a.source=="chat" else ("web","domain")))}
        mark=0
        for rows in stream(a):
            for kind,sid,i,ctx,key,target,full,choices in rows:
                cat="test" if a.mode=="test" else kind
                if counts[cat]>=(a.limit or TARGETS.get(cat,10000)): continue
                if key in keys or full in keys or target in banned or ctx+target in banned: continue
                doc=a.source+"/"+sid
                if doc in docs: continue
                identity=number(ctx+target)
                if identity in seen: continue
                seen.add(identity)
                print(f"{doc}/{i}",ctx,key,target,*choices,sep="\t",file=files[cat])
                counts[cat]+=1
            if sum(counts.values())//100000>mark:
                mark=sum(counts.values())//100000
                print(a.name,dict(counts),round(time.monotonic()-started,1),flush=True)
            active={"general":[a.source],"domain":["domain"],"contrast":["contrast"]}.get(a.mode,files)
            if all(counts[k]>=(a.limit or TARGETS.get(k,10000)) for k in active): break
    (dest/"complete.json").write_text(json.dumps(dict(counts=counts,args=vars(a))))
    print(a.name,dict(counts),"done",flush=True)


if __name__=="__main__":
    parser=argparse.ArgumentParser()
    parser.add_argument("source",choices=["chat","web"])
    parser.add_argument("name")
    parser.add_argument("--start",type=int,default=0)
    parser.add_argument("--end",type=int,required=True)
    parser.add_argument("--jobs",type=int,default=4)
    parser.add_argument("--mode",choices=["mixed","test","general","domain","contrast"],default="mixed")
    parser.add_argument("--limit",type=int)
    collect(parser.parse_args())
