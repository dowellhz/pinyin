"""Validate identical pretraining data, schedules, compute steps and exposures for the two widths."""
from __future__ import annotations
from collections import Counter
import argparse
from .data import OUT, rows, read, save, sha


def check_trajectories(curves, checkpoints, every):
    if len(curves)!=2 or any(len(t)!=checkpoints for t in curves):
        raise ValueError(f"Expected {checkpoints} checkpoints per width")
    before=0
    for i,(a,b) in enumerate(zip(*curves,strict=True),1):
        for k in ("step","tokens","chars","total","lr"):
            if a[k]!=b[k]: raise ValueError("Training exposure mismatch "+k)
        if a["step"]<=before or not i*every<=a["total"]<i*every+24576:
            raise ValueError("Incorrect training budget")
        if sum(a["tokens"].values())!=a["total"] or a["tokens"].keys()!=a["chars"].keys():
            raise ValueError("Invalid token counts")
        if any(not 0<n<a["tokens"][k] for k,n in a["chars"].items()):
            raise ValueError("Invalid character counts")
        before=a["step"]
    return curves[0][-1]


def audit(root,extend=False):
    names=("extend8","extend16") if extend else ("base","wide")
    directories=[root/"checkpoints"/d for d in names]
    files=[p/"schedule.json" for p in directories]
    plan=read(files[0])
    if any(read(path)!=plan for path in files[1:]): raise ValueError("Different training schedules")
    # Order within an epoch affects the seeded batch permutation.
    if any(sha(path)!=sha(files[0]) for path in files[1:]):
        raise ValueError("Schedules do not have the same byte order")
    expected={"chat":7,"web":32}
    if extend: expected.update(talk=4,more=32)
    manifest={}
    vocab=sha(root/"vocab.json")
    if set(plan)!=expected.keys(): raise ValueError("Unexpected sources")
    for source,epochs in plan.items():
        folder=(root/"extra" if source in {"talk","more"} else root)/"train"
        for epoch in epochs:
            for name,meta in epoch.items():
                if (read(folder/(name+".json"))!=meta or meta["vocab"]!=vocab
                    or meta["source"]!=source or meta["tokens"]!=meta["chars"]+meta["rows"]):
                    raise ValueError("Unexpected training source")
                if name not in manifest and sha(folder/(name+".u16.gz"))!=meta["sha"]:
                    raise ValueError("Training source changed")
                manifest[name]=meta
    if Counter(m["source"] for m in manifest.values())!=expected:
        raise ValueError("Unexpected number of training shards")
    curves=[list(rows(path/"valid.jsonl")) for path in directories]
    final=check_trajectories(curves,*((9,100_000_000) if extend else (18,75_000_000)))
    chosen={}
    for name,curve in zip(names,curves,strict=True):
        winner=max(curve,key=lambda row:sum(group[0] for group in row["scores"]))
        chosen[name]=dict(step=winner["step"],total=winner["total"],scores=[group[0] for group in winner["scores"]])
    result=dict(step=final["step"],tokens=final["tokens"],chars=final["chars"],
                corpus_chars=sum(m["chars"] for m in manifest.values()),
                clauses=sum(m["rows"] for m in manifest.values()),sources=len(manifest),
                trained_slots=final["total"],vocabulary=vocab,selected=chosen,
                schedules=[sha(p) for p in files],trajectory=[sha(p/"valid.jsonl") for p in directories])
    if extend:
        result["additional"]=dict(chars=sum(m["chars"] for m in manifest.values() if m["source"] in ("more","talk")),
                                  restored=sum(m.get("restored",0) for m in manifest.values()))
    save(root/("audit-extended.json" if extend else "audit.json"),result)
    print(result)
    return result


def rank_data(root):
    leakage=read(root/"leakage.json")
    expected=dict(leakage["ranks"],p12=read(root/"sentence-audit.json")["rank"])
    vocab=sha(root/"vocab.json")
    result={}
    for i in range(1,13):
        part=f"p{i:02}"
        meta=read(root/"rank"/(part+".json"))
        if (meta["vocab"]!=vocab or meta["rows"]<=0 or
                meta["source" if i<=10 else "sha_gz"]!=expected[part]):
            raise ValueError("Unexpected candidate training data "+part)
        result[str(i)]=meta
    return result


def check_rank_runs(runs,inputs):
    if len(runs)!=2: raise ValueError("Two ranking runs required")
    left,right=runs
    for key in ("steps","total","inputs","order","vocab"):
        if left[key]!=right[key]: raise ValueError("Ranking data mismatch "+key)
    options=[{k:v for k,v in run["args"].items() if k not in {"size","source","run"}} for run in runs]
    if (options[0]!=options[1] or left["inputs"]!={k:v["sha"] for k,v in inputs.items()}
        or any(left["vocab"]!=v["vocab"] for v in inputs.values())):
        raise ValueError("Different ranking conditions")
    a=options[0]
    b=a["batch"]
    if sorted(map(str,a["shards"]))!=sorted(inputs) or b<1:
        raise ValueError("Expected one complete pass")
    if (left["steps"]!=sum((v["rows"]+b-1)//b for v in inputs.values()) or
        left["total"]!=sum(v["rows"] for v in inputs.values())):
        raise ValueError("Incorrect number of ranking examples")
    return dict(steps=left["steps"],total=left["total"],order=left["order"],inputs=left["inputs"],options=a)


def ranking(root):
    base=root/"checkpoints"
    inputs=rank_data(root)
    runs=[]
    for width in ("8","16"):
        run=read(base/("fit"+width)/"summary.json")
        if (run["args"]["size"]!=width+"m" or run["source"]!=sha(base/("avg"+width)/"best.pt")
            or run.get("teacher") is not None):
            raise ValueError("Unexpected initial checkpoint")
        runs.append(run)
    result=check_rank_runs(runs,inputs)
    result["summaries"]=[sha(base/tag/"summary.json") for tag in ("fit8","fit16")]
    save(root/"audit-ranking.json",result)
    print("Matched ranking adaptation",result["steps"],result["total"],result["order"])


if __name__=="__main__":
    p=argparse.ArgumentParser()
    group=p.add_mutually_exclusive_group()
    group.add_argument("--extend",action="store_true")
    group.add_argument("--ranking",action="store_true")
    args=p.parse_args()
    if args.ranking: ranking(OUT)
    else: audit(OUT,args.extend)
