"""Read-only audit of paired held-out scores, latency and memory. Never selects weights."""
from __future__ import annotations

import argparse
from itertools import combinations
from pathlib import Path
import json
import math

import numpy as np

from .measure import (FINAL, ROOT, DEV, BINARY, LIB, paired, heldout_signatures, metrics, rows,
                      read, save, sha)


def exact_sign(wins,losses):
    """Two-sided paired exact test for discordant hits only."""
    n=wins+losses
    k=min(wins,losses)
    if not n or 2*k>=n-1: return 1.
    # Sum relative to the largest term in the lower tail to avoid factorial overflow.
    logp=math.lgamma(n+1)-math.lgamma(k+1)-math.lgamma(n-k+1)-n*math.log(2.)
    s=p=1.
    for i in range(k,0,-1):
        p*=i/(n-i+1)
        s+=p
        if p<1.e-15: break
    return min(1.,2.*s*math.exp(logp))


def compare(candidate,reference,labels,keys):
    result=paired(candidate==labels,reference==labels,keys)
    result.update(changed=int((candidate!=reference).sum()),
                  exact_p=exact_sign(result["wins"],result["losses"]))
    return result


def ratio_intervals(elapsed,ms_index,blocks=64,count=1000):
    """Paired block bootstrap. Keep shared short-term load variation within each block."""
    n=len(elapsed)
    if n<blocks*3: return None
    groups=math.ceil(n/blocks)
    rng=np.random.default_rng(84622)
    values=[]
    positions=np.arange(blocks)
    for _ in range(count):
        idx=(rng.integers(n,size=(groups,1))+positions).flatten()[:n]%n
        estimates=np.percentile(elapsed[idx],95,axis=0)
        values.append(estimates/estimates[ms_index])
    return np.percentile(values,[2.5,97.5],axis=0).T.tolist()


def evaluate(folder,name,spec=None):
    path={**DEV,**FINAL}[name]
    info=read(folder/(name+".json"))
    subset=info["counts"]["all"]
    if info["sha"]!=sha(path) or info["limit"] is not None or info["repeats"]!=1:
        raise ValueError("Expected the complete split")
    if spec:
        for k in ("models","binary","library"):
            if info[k]!=spec[k]: raise ValueError(f"Changed {k}")
        if spec["files"][name]!=info["sha"]: raise ValueError("Mismatch with original split")
    with np.load(folder/(name+".npz"),allow_pickle=False) as stored:
        scores=stored["scores"]
        times=stored["times"]
        tags=stored["models"].tolist()
        if (str(stored["sha"])!=info["sha"] or json.loads(str(stored["stamps"]))!=info["models"]
            or tags!=list(info["models"])):
            raise ValueError("Per-row results do not match summary")
    data=list(rows(path))
    if times.shape!=(len(data),len(tags)) or scores.shape!=times.shape+(8,):
        raise ValueError("Incomplete results")
    if not np.isfinite(times).all() or np.isnan(scores).any() or (times<0).any():
        raise ValueError("Invalid score or timer")
    if metrics(data,tags,scores,times)!=info["counts"]:
        raise ValueError("Aggregate vs individual results mismatch")
    target=np.array([r["choices"].index(r["target"]) if r["target"] in r["choices"] else -1 for r in data])
    keys=np.array([r["keys"] for r in data])
    timed=np.array([len(r["choices"])>1 for r in data])
    predictions=scores.argmax(2)
    ref=tags.index("ms") if "ms" in tags else 0
    ratio=ratio_intervals(times[timed],ref) if spec else None
    result=dict(rows=len(data),recalled=subset["recalled"],second=subset["second"],comparisons={},latency={})
    for x,y in combinations(range(len(tags)),2):
        result["comparisons"][tags[y]+"_vs_"+tags[x]]=compare(predictions[:,y],predictions[:,x],target,keys)
    for i,k in enumerate(tags):
        result["latency"][k]=dict(ratio=subset["models"][k]["p95"]/subset["models"][tags[ref]]["p95"],
                                  ci95=ratio[i] if ratio else None)
    if spec and name=="general":
        tag=spec["primary"]
        m=subset["models"][tag]
        checks=dict(paired_lower=m["delta"]["ci95"][0]>0,
                    spelling_lower=m["delta"]["cluster_ci95"][0]>0,
                    absolute_latency=m["p95"]<=spec["latency_ms"],
                    relative_latency=result["latency"][tag]["ratio"]<=spec["ratio"])
        result["decision"]=dict(primary=tag,checks=checks,passed=all(checks.values()))
    return result


def verdict(folder):
    spec=read(folder/"frozen.json")
    if spec.get("version")!=3 or spec["analysis"]!={k:sha(Path(__file__).with_name(k))
                                                   for k in ("measure.py","verdict.py")}:
        raise ValueError("Changed scoring code")
    if spec["files"]!=heldout_signatures() or spec["binary"]!=sha(BINARY) or spec["library"]!=sha(LIB):
        raise ValueError("Cannot verify this frozen study")
    if any(sha(ROOT/name)!=stamp for name,stamp in spec["evidence"].items()):
        raise ValueError("Experiment records changed")
    mem=read(folder/"memory.json")
    if mem["models"]!=spec["models"]: raise ValueError("Different memory configuration")
    for name,values in mem["runs"].items():
        if len(values)<3 or np.median(values)!=mem["medians"][name]:
            raise ValueError("Invalid memory measurement")
    results={name:evaluate(folder,name,spec) for name in FINAL}
    output=dict(freeze=sha(folder/"frozen.json"),sets=results,memory_mib=mem["medians"])
    if (folder/"typing.json").exists():
        from .keystrokes import verify
        output["typing"]=verify(folder)
    save(folder/"verdict.json",output)
    print(results["general"]["decision"],flush=True)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("folder")
    p.add_argument("--dev",choices=list(DEV))
    a=p.parse_args()
    folder=ROOT/a.folder
    if a.dev: print(evaluate(folder,a.dev))
    else: verdict(folder)
