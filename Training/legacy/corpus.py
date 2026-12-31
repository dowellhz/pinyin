"""Stream LCCC and FineWeb-2 through the public QingPin decoder on macOS."""
import argparse
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from contextlib import ExitStack
import gzip
import hashlib
import itertools
import json
from pathlib import Path
import re
import subprocess
import sys
import time

from prepare import ROOT, CONVERT, excluded, lazy_pinyin, number

CHAT = "2162e0ed923fba62329cabf7e1493fbe59248afc94a62508e4abdea61e624627"
FOOTER = "fa59cd25a0210565e830fa296a68d22e2cf9049011386168d86301d510d17cd2"
WEB_BYTES = 689324147
WEB_GROUPS = 300
WEB = "d4693e44ff30155a7460f627304f2d9a97aa322596757a62e7493427b2ed094e"
SPLITS = ("train", "valid", "test")
# Keep Chinese-only phrases, without digit sequences, links or contact handles.
CLEAN = re.compile(r"[一-鿿]{5,23}")
CUT = re.compile(r"[。！？!?，,；;：、…\n]+")
NOISE = re.compile(r"(.)\1\1|(.{2,4})\2\2|回复@|转发微博|网页链接|点击|扫码|关注我们|"
                   r"微信号|手机号|联系方式|联系电话|身份证|加微信|免责声明|博彩|赌博|"
                   r"最新网址|免费领取|广告|版权所有|本站|上一篇|下一篇|文章来源|登录注册|"
                   r"下载地址|未经授权|阅读原文|举报|一键分享|网页快照|数据来源")


def digest(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def check_sources(root):
    for name, expected in [("chat.gz",CHAT), ("web.footer",FOOTER), ("web.prefix",WEB)]:
        if digest(root/name) != expected:
            raise ValueError(f"Source mismatch: {name}")


def documents(source, root):
    if source=="chat":
        with gzip.open(root/"chat.gz","rt",encoding="utf8") as f:
            for i,line in enumerate(f):
                turns = json.loads(line)
                # Each turn is an independent utterance. Do not give the
                # model text that the other participant typed as context.
                yield str(i), [t.replace(" ","") for t in turns]
    else:
        import pyarrow as pa
        import pyarrow.parquet as pq
        metadata=pq.read_metadata(pa.BufferReader(b"PAR1"+(root/"web.footer").read_bytes()))
        if metadata.row_group(WEB_GROUPS).column(0).dictionary_page_offset != WEB_BYTES:
            raise ValueError("Parquet prefix not aligned")
        pf=pq.ParquetFile(root/"web.prefix",metadata=metadata)
        for batch in pf.iter_batches(row_groups=list(range(WEB_GROUPS)),batch_size=128,
                                     columns=["id","text","language","language_score","minhash_cluster_size"],
                                     use_threads=False):
            for r in batch.to_pylist():
                if r["language"]=="cmn" and r["language_score"]>=.90 and r["minhash_cluster_size"]<=10:
                    yield r["id"], [r["text"][:3000]]


def setup(exclude, previous, folder):
    global banned, badkeys, work
    work=folder
    banned,badkeys=excluded(exclude)
    if previous:
        for split in ("valid","test"):
            with (previous/(split+".jsonl")).open() as f:
                for line in f:
                    t=json.loads(line)
                    banned.update([t["target"], t["context"]+t["target"]])
                    badkeys.add(t["keys"])


def extract(source, sid, parts):
    candidates=[]
    for turn in parts:
        for clause in CUT.split(turn):
            raw=clause.strip(" “”“”‘’（）《》")
            if CLEAN.fullmatch(raw) and not NOISE.search(raw):
                candidates.append(raw)
    if not candidates:
        return []
    offset=number("offset/"+sid)%len(candidates)
    rows=[]
    for raw in (candidates[offset:]+candidates[:offset])[:9]:
        text=CONVERT.convert(raw)
        if text in banned or not CLEAN.fullmatch(text):
            continue
        h=number("span/"+text)
        # Prefer short context-dependent completions but keep full utterances.
        n=len(text) if h%5==0 and len(text)<=12 else min(len(text)-2,2+(h//5)%5)
        context,target=text[:-n],text[-n:]
        if target in banned:
            continue
        py=lazy_pinyin(text)
        key="".join(py[-n:])
        if (len(py)!=len(text) or not re.fullmatch("[a-z]{2,63}",key)
                or key in badkeys or "".join(py) in badkeys):
            continue
        # Keep a source document together, discarding any subsequent phrase
        # that would put the same spelling into another fold.
        bucket=number("keys/"+key)%100
        split="test" if bucket<5 else "valid" if bucket<10 else "train"
        if rows and split!=rows[0][0]:
            continue
        rows.append((split,context,key,target))
        if len(rows)==(1 if source=="chat" else 5):
            break
    return rows


def decode_line(key, line):
    got,*words=line.split("\t")
    if got!=key:
        raise ValueError("Misaligned engine output")
    # Match han() in Sources/SmartRanker.mm, including the basic CJK range.
    return [w for w in words if re.fullmatch("[一-鿿]{1,24}",w)]


def process(request):
    source,docs=request
    extracted=[]
    for sid,turns in docs:
        rows=extract(source,sid,turns)
        for idx,(split,ctx,key,target) in enumerate(rows):
            extracted.append((sid,idx,split,ctx,key,target))
    keys=list(dict.fromkeys(r[4] for r in extracted))
    if not keys:
        return []
    result=subprocess.run([work/"pool",work/"words.bin"],text=True,check=True,
                          input="".join(k+"\n" for k in keys),stdout=subprocess.PIPE)
    pools={}
    for key,line in zip(keys,result.stdout.splitlines(),strict=True):
        pools[key]=decode_line(key,line)
    return [(*r,pools[r[4]]) for r in extracted]


def iterate(executor, source, root, jobs):
    docs=documents(source,root)
    chunk=2000 if source=="chat" else 400
    # Bound outstanding inputs even when workers fall behind decompression.
    tasks=[]
    for group in itertools.batched(docs,chunk):
        tasks.append(executor.submit(process,(source,group)))
        if len(tasks)>=jobs*2:
            yield tasks.pop(0).result()
    for task in tasks:
        yield task.result()


def collect(args):
    root,out=args.source.resolve(),args.out.resolve()
    check_sources(root)
    out.mkdir(parents=True, exist_ok=False)
    subprocess.run([sys.executable,"Tools/lexicon.py",out/"words.bin"],check=True,cwd=ROOT)
    subprocess.run(["clang","-O2","-fobjc-arc","-ISources","-framework","Foundation",
                    "Sources/Candidate.m", "Sources/Engine.m","Sources/English.m","Training/legacy/pool.m","-o",out/"pool"],
                   check=True,cwd=ROOT)
    freq=Counter()
    counts={}
    seen=set()
    used=Counter()
    started=time.monotonic()
    with ExitStack() as stack:
        streams={s:stack.enter_context((out/(s+".jsonl")).open("w")) for s in SPLITS}
        credits=stack.enter_context((out/"credits.tsv").open("w"))
        executor=stack.enter_context(ProcessPoolExecutor(args.jobs, initializer=setup,
                                           initargs=(args.exclude,args.previous,out)))
        for source in ("web","chat"):
            quota=args.web if source=="web" else args.total-used["train"]
            count=counts[source]=Counter()
            mark=0
            for batch in iterate(executor,source,root,args.jobs):
                for sid,idx,split,ctx,key,target,choices in batch:
                    count["processed"]+=1
                    identity=number(ctx+target)
                    if identity in seen:
                        count["duplicate"]+=1
                        continue
                    seen.add(identity)
                    count[split+"_before_filter"]+=1
                    if split=="train":
                        if target not in choices or len(choices)<2:
                            count["missing" if target not in choices else "single"]+=1
                            continue
                        freq.update(ctx+"".join(choices))
                        count["rank_"+str(choices.index(target)+1)]+=1
                    count[split]+=1
                    used[split]+=1
                    uid=f"{source}/{sid}/{idx}"
                    print(uid,source,sid,sep="\t",file=credits)
                    t=dict(id=uid,context=ctx,keys=key,target=target,choices=choices)
                    print(json.dumps(t,ensure_ascii=False,separators=(",",":")),file=streams[split])
                    if count["train"]==quota:
                        break
                if count["train"]//25000>mark or count["train"]==quota:
                    mark=count["train"]//25000
                    print(source,dict(used),round(time.monotonic()-started,1),"s",flush=True)
                if count["train"]==quota:
                    break
            print(source,dict(count),flush=True)
    if used["train"]!=args.total:
        raise ValueError("Insufficient training examples")
    tokens=["<pad>","<unk>","<sep>"]+[c for c,_ in freq.most_common(8189)]
    (out/"tokens.json").write_text(json.dumps(tokens,ensure_ascii=False))
    metadata=dict(source=dict(lccc=CHAT,fineweb_prefix=WEB,fineweb_footer=FOOTER),
                  dictionary=digest(out/"words.bin"),tokens=len(tokens),counts=counts,
                  total=used, excluded={str(p):digest(ROOT/p) for p in args.exclude},
                  files={p.name:digest(p) for p in out.iterdir() if p.suffix in (".tsv",".jsonl",".json")})
    (out/"manifest.json").write_text(json.dumps(metadata,indent=2)+"\n")


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("source",type=Path)
    p.add_argument("out",type=Path)
    p.add_argument("--previous",type=Path)
    p.add_argument("--exclude",action="append",default=[])
    p.add_argument("--jobs",type=int,default=4)
    p.add_argument("--total",type=int,default=1000000)
    p.add_argument("--web",type=int,default=300000)
    args=p.parse_args()
    if args.jobs<1 or not 0<args.web<args.total:
        p.error("Expected workers and positive quotas for both datasets")
    collect(args)
