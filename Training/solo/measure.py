"""Native score replay on Mac. Bind every run to the exact graphs, text and binary."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import threading
import time

import numpy as np

from ambiguity.common import BASE, NEW, SCALE, MS, REF, read, save, sha, rows, unseen

ROOT=BASE/"solo"
LIB=BASE.parent/"smart/onnxruntime-osx-arm64-1.23.2/lib/libonnxruntime.1.23.2.dylib"
BINARY=ROOT/"replay"
DEV={"mixed":SCALE/"bench/mixed-valid.jsonl","valid":BASE/"data-v2/valid.jsonl",
     "hom-dev":NEW/"dev.jsonl","strict-dev":ROOT/"strict-dev.jsonl"}
FINAL={"general":ROOT/"general.jsonl","strict":ROOT/"strict.jsonl","hom":NEW/"eval.jsonl"}
BASELINES={"ms":str(MS),"hybrid":str(MS)+"::"+str(REF),"old16":str(SCALE/"results")}
LIMIT_MS=6.
LIMIT_RATIO=1.10


class LoadSample:
    """Retain background load for interpretation only, without inspecting other processes."""
    def __enter__(self):
        self.values=[os.getloadavg()[0]]
        self.stop=threading.Event()
        def sample():
            while not self.stop.wait(5.):
                self.values.append(os.getloadavg()[0])
        self.thread=threading.Thread(target=sample,daemon=True)
        self.thread.start()
        return self.values

    def __exit__(self,*args):
        self.stop.set()
        self.thread.join()
        self.values.append(os.getloadavg()[0])


def paths(item):
    if item in BASELINES: return item,BASELINES[item]
    name, folder=item.split("=",1)
    if not re.fullmatch("[A-Za-z][A-Za-z0-9_-]*",name) or name in {*BASELINES,"engine"}:
        raise ValueError("Invalid name "+name)
    return name,folder


def process_metrics(stderr):
    # Local frameworks sometimes log a message on teardown after the metrics.
    # Require exactly one JSON result. Never guess which run produced a row.
    lines=[s for s in stderr.splitlines() if s.startswith('{"rows":')]
    if len(lines)!=1: raise ValueError("Expected exactly one replay report")
    result=json.loads(lines[0])
    result["diagnostic_lines"]=len(stderr.splitlines())-1
    return result


def describe(folder):
    parts=[Path(p) for p in str(folder).split("::")]
    folder=parts[0]
    if (folder/"ranker-int8.onnx").exists():
        files=["ranker-int8.onnx","vocab.json"]
    elif (folder/"lm_step.ort").exists():
        files=["lm_step.ort","vocab.json","model.json"]
    else:
        native=(folder/"lm.qpc").exists()
        files=["lm.qpc" if native else "lm.onnx","vocab.json","model.json"]
        meta=read(folder/"model.json")
        if (meta["graph"]!=sha(folder/files[0]) or meta["vocabulary"]!=sha(folder/files[1])
                or meta["format"]!=("qingpin-native-v1" if native else "qingpin-causal-v1")):
            raise ValueError("Stale model metadata")
    files=[folder/f for f in files]
    if len(parts)>1:
        files.extend(parts[1]/f for f in ["small-vocab.json","small.json","small.onnx"])
    return {f.name:sha(f) for f in files}


def signature(models):
    return {name:describe(f) for name,f in models.items()}


def heldout_signatures():
    # Bind to the original split manifests, even before the first replay.
    expected={"general":read(ROOT/"holdout.json")["sha"],"strict":read(ROOT/"strict.json")["strict"]["sha"],
              "hom":read(NEW/"holdout.json")["splits"]["eval"]["sha"]}
    if any(sha(path)!=expected[k] for k,path in FINAL.items()):
        raise ValueError("Reserved evaluation file changed")
    return expected


def protocol(models,primary):
    from .keystrokes import protocol as keyboard
    if not ("ms" in models and primary in models and primary not in BASELINES):
        raise ValueError("Require a reference and independent primary")
    files=heldout_signatures()
    selected=read(ROOT/"selection.json")
    if (selected["primary"]!=primary or selected["selection"]!=sha(ROOT/"selection.md") or
        any(describe(models[k])!=v for k,v in selected["models"].items())):
        raise ValueError("Model differs from the recorded development comparison")
    native={tag:stamp["lm.qpc"] for tag,stamp in signature(models).items() if "lm.qpc" in stamp}
    if {tag:item["graph"] for tag,item in selected["lineage"]["exports"].items()}!=native:
        raise ValueError("Expected exports with verified training histories")
    evidence={}
    records=["selection.md","selection.json","audit.json","audit-extended.json","audit-ranking.json",
             "leakage.json","sentence-audit.json"]
    for item in ("adaptation.md","audit-aux.json","shortlist.json"):
        if (ROOT/item).is_file(): records.append(item)
    if (ROOT/"shortlist.json").is_file():
        shortlist=read(ROOT/"shortlist.json")
        pick={k:shortlist["candidates"][name]["graph"] for k,name in shortlist["selection"].items()}
        if native!=pick: raise ValueError("Selected weights differ from screened candidates")
    if any("13" in v.get("shards",{}) for v in selected["lineage"]["checkpoints"].values()):
        records.append("join-audit.json")
    for item in records:
        path=ROOT/item
        if not path.is_file(): raise ValueError("Missing training audit "+item)
        if item in ("leakage.json","sentence-audit.json","join-audit.json") and read(path)["files"]!=files:
            raise ValueError("Training audit refers to different held-out data")
        evidence[item]=sha(path)
    return dict(models=signature(models),primary=primary,binary=sha(BINARY),
                files=files,library=sha(LIB),typing=keyboard(),evidence=evidence,
                latency_ms=LIMIT_MS,ratio=LIMIT_RATIO,decision="general paired and spelling-clustered 95% lower bounds > 0 and p95",
                analysis={k:sha(Path(__file__).with_name(k)) for k in ("measure.py","verdict.py")},
                secondary=["strict","hom","typing"],version=3)


def paired(a,b,keys):
    d=a.astype(float)-b
    if not len(d): raise ValueError("Empty comparison")
    avg=float(d.mean())
    def bounds(se):
        return [float(100*(avg+z*se)) for z in (-1.96,1.96)]
    _,index=np.unique(keys,return_inverse=True)
    sums=np.bincount(index,weights=d-avg)
    m=len(sums)
    cluster=np.linalg.norm(sums)/len(d)*(m/max(m-1,1))**.5
    return dict(wins=int((d>0).sum()),losses=int((d<0).sum()),pp=100*avg,
                ci95=bounds(d.std(ddof=1)/np.sqrt(len(d))) if len(d)>1 else None,
                clusters=m,cluster_ci95=bounds(cluster) if m>1 else None)


def metrics(data,models,scores,times):
    groups=np.array([r["id"].split("/")[0] for r in data])
    keys=np.array([r["keys"] for r in data])
    length=np.array([len(r["target"]) for r in data])
    gold=np.array([r["choices"].index(r["target"]) if r["target"] in r["choices"] else -1 for r in data])
    timed=np.array([len(r["choices"])>1 for r in data])
    n=len(data)
    predictions={"engine":np.zeros(n,int)}
    ranks={"engine":np.broadcast_to(np.arange(8),(n,8))}
    for i,name in enumerate(models):
        ranks[name]=np.argsort(-scores[:,i],axis=1,kind="stable")
        predictions[name]=ranks[name][:,0]
    def subset(mask):
        count=int(mask.sum())
        base=predictions.get("ms",predictions["engine"])[mask]
        result={"rows":count,"recalled":int((gold[mask]>=0).sum()),"second":int((gold[mask]==1).sum()),
                "timed":int((timed&mask).sum()),"models":{}}
        for i,name in enumerate(predictions):
            pred=predictions[name][mask]
            y=gold[mask]
            hit=pred==y
            info=dict(top1=int(hit.sum()),top3=int((ranks[name][mask,:3]==y[:,None]).any(axis=1).sum()),
                      lost_first=int(((y==0)&~hit).sum()),promoted_second=int(((y==1)&hit).sum()),
                      changed=int((pred!=base).sum()),delta=paired(hit,base==y,keys[mask]))
            if i>0 and result["timed"]:
                elapsed=times[mask,i-1]
                measured=times[mask&timed,i-1]
                p50,p95,p99=np.percentile(measured,[50,95,99])
                info.update(p50=float(p50),p95=float(p95),p99=float(p99),over6=int((measured>LIMIT_MS).sum()),
                            timely=int((np.where(elapsed>LIMIT_MS,0,pred)==y).sum()))
            result["models"][name]=info
        return result
    masks={"all":np.ones(n,dtype=bool),"chat":groups=="chat","web":groups=="web",
           "short":length<=2,"long":length>=5,"no_context":np.array([not r["context"] for r in data]),
           "held_spelling_from_review":np.array([unseen(k) for k in keys])}
    return {name:subset(mask) for name,mask in masks.items() if mask.sum()>=2}


def score(path,models,output,*,limit=None,repeats=1):
    t=time.monotonic()
    data=list(rows(path))[:limit]*repeats
    n=len(data)
    stamps=signature(models)
    scores=np.full((n,len(models),8),-np.inf,dtype=np.float32)
    times=np.empty((n,len(models)),np.float64)
    # Never feed expected answers or source names to the scorer.
    enc="".join(json.dumps(dict(context=r["context"],choices=r["choices"]),ensure_ascii=False)+"\n" for r in data)
    with LoadSample() as load:
        result=subprocess.run([BINARY,LIB,*models.values()],input=enc,text=True,capture_output=True)
    if result.returncode:
        raise RuntimeError(f"Replay exited {result.returncode}: {result.stderr[-800:]}")
    meta=process_metrics(result.stderr)
    meta.update(load_1m=load,cpus=os.cpu_count())
    if meta["rows"]!=n or signature(models)!=stamps: raise ValueError("Replay changed")
    for i,(r,line) in enumerate(zip(data,result.stdout.splitlines(),strict=True)):
        idx,*parts=line.split("\t")
        if int(idx)!=i or len(parts)!=len(models): raise ValueError("Replay misaligned")
        for j,part in enumerate(parts):
            values=np.fromstring(part,sep=" ",dtype=float)
            if len(values)!=len(r["choices"])+1 or not np.isfinite(values).all():
                raise ValueError("Invalid graph result")
            times[i,j]=values[0]
            scores[i,j,:len(values)-1]=values[1:]
    stats=metrics(data,models,scores,times)
    output.parent.mkdir(exist_ok=True,parents=True)
    np.savez(output.with_suffix(".npz"),stamps=json.dumps(stamps),times=times,scores=scores,
             models=list(models),sha=sha(path))
    info=dict(sha=sha(path),models=stamps,process=meta,repeats=repeats,limit=limit,library=sha(LIB),
              binary=sha(BINARY),counts=stats,seconds=round(time.monotonic()-t,3))
    save(output.with_suffix(".json"),info)
    print(str(output),n,info["seconds"],{k:(v["top1"],round(v.get("p95",0.),3),v.get("over6",0))
          for k,v in stats["all"]["models"].items()},flush=True)
    return info


def memory(models,folder,runs=3):
    data=list(rows(DEV["mixed"]))[:500]
    enc="".join(json.dumps(dict(context=r["context"],choices=r["choices"]),ensure_ascii=False)+"\n" for r in data)
    values={k:[] for k in models}
    for i in range(runs):
        for name,path in models.items():
            p=subprocess.run([BINARY,LIB,path],input=enc,text=True,capture_output=True,check=True)
            row=process_metrics(p.stderr)
            if row["rows"]!=len(data) or min(row["before"],row["warm"])<0: raise ValueError("Memory measurement failed")
            values[name].append(row["warm"]-row["before"])
    save(folder/"memory.json",dict(models=signature(models),runs=values,
         medians={k:float(np.median(v)) for k,v in values.items()}))


def main(a):
    models=dict(paths(item) for item in a.models)
    if len(models)!=len(a.models): raise ValueError("Duplicate model names")
    if a.limit is not None and a.limit<1 or a.repeats<1:
        raise ValueError("Must replay at least one row")
    folder=ROOT/a.name
    folder.mkdir(exist_ok=True,parents=True)
    frozen=folder/"frozen.json"
    if a.freeze:
        if any(folder.iterdir()): raise FileExistsError(folder)
        save(frozen,protocol(models,a.freeze))
        print(frozen,sha(frozen),flush=True)
    if frozen.exists() and protocol(models,read(frozen)["primary"])!=read(frozen):
        raise ValueError("Frozen test configuration changed")
    if a.memory:
        if (folder/"memory.json").exists(): raise FileExistsError(folder/"memory.json")
        memory(models,folder)
    for name in a.sets:
        if name in FINAL:
            spec=read(frozen)
            if a.limit or a.repeats!=1 or protocol(models,spec["primary"])!=spec:
                raise ValueError("Frozen test mismatch")
        path={**FINAL,**DEV}[name]
        out=folder/name
        if out.with_suffix(".json").exists(): raise FileExistsError(out)
        score(path,models,out,limit=a.limit,repeats=a.repeats)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("name")
    p.add_argument("models",nargs="+")
    p.add_argument("--sets",nargs="+",choices=[*DEV,*FINAL],default=[])
    p.add_argument("--limit",type=int)
    p.add_argument("--repeats",type=int,default=1)
    p.add_argument("--freeze",metavar="PRIMARY")
    p.add_argument("--memory",action="store_true")
    main(p.parse_args())
