"""Alternate order in the native scorer. Freeze on validation before new data."""
from collections import Counter
import hashlib
import json
from pathlib import Path
import random
import subprocess
import sys

import numpy as np
from scale_results import delta

ROOT=Path("build/qp-train/scale")
RESULTS=ROOT/"results"
LIB="build/smart/onnxruntime-osx-arm64-1.23.2/lib/libonnxruntime.1.23.2.dylib"
HOLDOUT="94abcef3cfc730bb5252efa0da02c7f129455599bd3bba45f6d1dcd0a9aaf1d9"


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def sample():
    rows=(ROOT/"bench/valid.jsonl").read_text().splitlines()
    order=list(range(len(rows)))
    random.Random(334).shuffle(order)
    samples=[]
    counts=Counter()
    for i in order:
        source=json.loads(rows[i])["id"].split("/")[0]
        if counts[source]>=4000: continue
        samples.append(i)
        counts[source]+=1
        if len(samples)==8000: break
    assert min(counts.values())==4000
    path=ROOT/"bench/mixed-valid.jsonl"
    path.write_text("".join(rows[i]+"\n" for i in samples))
    return path,samples


def evaluate(name,final=False):
    root=RESULTS/name
    artifacts=["small.onnx","small.json","small-vocab.json"]
    sha={p:digest(root/p) for p in artifacts}
    cfg=json.loads((root/"small.json").read_text())
    assert cfg["graph"]==sha["small.onnx"] and cfg["vocabulary"]==sha["small-vocab.json"]
    if final:
        selection=json.loads((RESULTS/"frozen.json").read_text())
        assert name==selection["name"] and selection["files"]==sha
        data=ROOT/"bench/final.jsonl"
        assert digest(data)==HOLDOUT
        split="final"
    else:
        data,order=sample()
        split="mixed-valid"
    out=root/(split+".tsv")
    with out.open("w") as f:
        subprocess.run([ROOT/"fast",LIB,"build/smart/ms",root,data],stdout=f,check=True)
    m=np.loadtxt(out)
    rows=[json.loads(line) for line in data.open()]
    assert np.array_equal(m[:,0],np.arange(len(rows)))
    gold=np.array([r["choices"].index(r["target"]) if r["target"] in r["choices"] else -1 for r in rows])
    multi=np.array([len(r["choices"])>=2 for r in rows])
    groups=np.array([r["id"].split("/")[0] for r in rows])
    assert np.array_equal(m[:,3]>0,multi) and np.array_equal(m[:,4]>0,multi)
    if not final:
        val=np.load(root/"validation.npz")
        combined=val["base"]+cfg["weight"]*val["student"]/val["lengths"][:,None]**cfg["power"]-cfg["cost"]*np.log(np.arange(1,9))
        mismatch=[int((pred[order].argmax(1)!=m[:,i+1]).sum()) for i,pred in enumerate((val["base"],combined))]
        if max(mismatch)>2: raise ValueError(f"Native vs validation mismatch: {mismatch}")
    result=dict(name=name,files=sha,benchmark=digest(data),valid=cfg["top1"],model_bytes=(root/"small.onnx").stat().st_size)
    for group,ix in [("all",gold>=-1),("chat",groups=="chat"),("web",groups=="web")]:
        g=gold[ix]
        a=m[ix,1]==g
        b=m[ix,2]==g
        times=m[ix&multi,3:5]
        p50,p95,p99=np.percentile(times,[50,95,99],axis=0)
        metrics=dict(total=len(g),baseline=int(a.sum()),combined=int(b.sum()),delta=delta(b,a),
                     second=int((g==1).sum()),second_first=[int((h&(g==1)).sum()) for h in (a,b)],
                     first_lost=[int((~h&(g==0)).sum()) for h in (a,b)],recalled=int((g>=0).sum()),
                     timed=len(times),p50=p50.tolist(),p95=p95.tolist(),p99=p99.tolist(),
                     over6=(times>6).sum(0).tolist(),ratio=float(p95[1]/p95[0]))
        result[group]=metrics
    a=result["all"]
    result["meets_latency"]=a["ratio"]<=1.1 and a["p95"][1]<=6
    result["meets_accuracy"]=a["combined"]>a["baseline"] and a["delta"]["ci95"][0]>0
    print(name,split,result["valid"],a,flush=True)
    (root/(split+".json")).write_text(json.dumps(result,indent=2)+"\n")
    return result


def freeze(names):
    trials=[json.loads((RESULTS/name/"mixed-valid.json").read_text()) for name in names]
    eligible=[r for r in trials if r["meets_latency"] and r["valid"]>37718]
    if not eligible: raise ValueError("No eligible candidate")
    chosen=max(eligible,key=lambda t:(t["valid"],-t["model_bytes"]))
    with (RESULTS/"frozen.json").open("x") as f: json.dump(chosen,f,indent=2)
    print("Frozen on validation",chosen["name"],chosen["valid"])


if __name__=="__main__":
    if sys.argv[1]=="freeze": freeze(sys.argv[2:])
    elif sys.argv[1]=="final":
        evaluate(json.loads((RESULTS/"frozen.json").read_text())["name"],True)
    elif sys.argv[1]=="valid":
        for name in sys.argv[2:]: evaluate(name)
    else: raise ValueError("Expected valid, freeze or final")
