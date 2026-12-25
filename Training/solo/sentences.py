"""Exercise app decisions separately from the fixed-pool ranking protocol."""
from __future__ import annotations
from pathlib import Path
import argparse
from collections import Counter
import json
import re
import subprocess

import numpy as np

from .data import pinyin, dump
from .measure import DEV, FINAL, ROOT, BASE, MS, LIB, rows, save, sha
from ambiguity.common import ROOT as PROJECT


def validation():
    # All spelling decisions are made before looking at any model score.
    for name in ("mixed","strict-dev"):
        for r in rows(DEV[name]):
            text=r["context"]+r["target"]
            key="".join(pinyin(text))
            if not re.fullmatch("[a-z]{1,63}",key): continue
            yield dict(id=r["id"],context="",keys=key,target=text)


def fixed():
    for line in (PROJECT/"Tests/RankingCases.tsv").read_text().splitlines():
        if not line or line.startswith("#"): continue
        group,ctx,k,text=line.split("\t")
        yield dict(id=group,context="" if ctx=="-" else ctx,keys=k,target=text)


def apply(folder,items):
    exe=ROOT/("engine-native" if (folder/"lm.qpc").exists() else "engine-ort")
    payload="".join(r["context"]+"\t"+r["keys"]+"\n" for r in items)
    output=subprocess.run([exe,BASE/"data-v2/words.bin",folder,LIB],input=payload,text=True,
                          capture_output=True,check=True)
    details=[json.loads(line) for line in output.stdout.splitlines()]
    if len(details)!=len(items): raise RuntimeError("Misaligned sentence replay")
    return details


def summary(items,details):
    totals=Counter()
    times=[]
    for r,t in zip(items,details,strict=True):
        good=r["target"]
        base=t["base"][:1]==[good]
        now=t["out"][:1]==[good]
        totals.update(total=1,base=int(base),ranked=int(now),lost=int(base and not now),
                      fixed=int(now and not base),second=int(good in t["out"][1:2]),page=int(good in t["out"]),
                      available=int(good in t["pool"] or good in t["base"]),ran=int(bool(t["scores"])))
        if t["scores"]: times.append(t["ms"])
    return dict(**totals,p95=float(np.percentile(times,95)) if times else None)


def main(a):
    for name in a.sets:
        if name=="cases": items=list(fixed())
        elif name=="sent-dev": items=list(validation())
        elif name in ("short-dev","join-dev"): items=list(rows(ROOT/(name+".jsonl")))
        elif name in DEV: items=list(rows(DEV[name]))
        else:
            frozen=ROOT/"final/frozen.json"
            if not frozen.is_file() or sha(FINAL[name])!=json.loads(frozen.read_text())["files"][name]:
                raise ValueError("Freeze primary models before doing any final replay")
            items=list(rows(FINAL[name]))
        details=apply(a.model,items)
        stats=summary(items,details)
        if name=="cases":
            for r,row in zip(items,details):
                if row["out"][:1]!=[r["target"]]:
                    print(r["keys"],r["target"],row["base"][:1],row["out"][:2],flush=True)
        path=ROOT/a.run
        path.mkdir(exist_ok=True,parents=True)
        save(path/(name+".json"),dict(**stats,model=sha(a.model/"model.json")))
        if name not in FINAL: dump(path/(name+".jsonl"),details)
        print(name,stats,flush=True)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("run")
    p.add_argument("model",type=Path)
    p.add_argument("--sets",nargs="+",default=["cases","sent-dev"],choices=["cases","sent-dev","short-dev","join-dev",*DEV,*FINAL])
    main(p.parse_args())
