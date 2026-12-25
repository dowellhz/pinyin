"""Measure production Session.key(), including partial lookups, real timeouts and fallback."""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile
import numpy as np

from .data import pinyin
from .measure import (BASE, DEV, FINAL, ROOT, LIB, LoadSample, paths, signature, paired, rows, read, save,
                      sha, process_metrics)

WORD_LIST=BASE/"data-v2/words.bin"
PER_GROUP=1000
BLOCKS=6
SALT="qp-sessions-v1/"
EXECUTABLES={k:ROOT/("typing-"+k) for k in ("native","ort")}


def protocol():
    return dict(mode="real, no inter-key pause",limit=PER_GROUP,blocks=BLOCKS,salt=SALT,word_list=sha(WORD_LIST),
                binaries={k:sha(p) for k,p in EXECUTABLES.items()},code=sha(Path(__file__)))


def sample(data,n):
    # Start with documents, not correct predictions, candidate lists or key lengths.
    result=[]
    order=lambda r:hashlib.sha256((SALT+r["id"]).encode()).digest()
    for k in ("chat","web"):
        group=sorted((r for r in data if r["id"].startswith(k+"/")),key=order)
        phrases=[]
        used=set()
        for r in group:
            if len(phrases)>=n: break
            uid=r["id"].rsplit("/",1)[0]
            if uid in used or not r["context"]: continue
            text=r["context"]+r["target"]
            full="".join(pinyin(text))
            if not re.fullmatch("[a-z]{1,63}",full): continue
            used.add(uid)
            phrases.append(dict(id=r["id"],context="",target=text,keys=full,kind="full"))
        if len(phrases)!=n: raise ValueError(f"Not enough complete {k} phrases")
        result+=phrases
        words=[]
        for r in group:
            if len(words)>=n: break
            uid=r["id"].rsplit("/",1)[0]
            if uid in used or not r["context"] or not re.fullmatch("[a-z]{1,63}",r["keys"]): continue
            used.add(uid)
            words.append(dict(id=r["id"],context=r["context"],target=r["target"],keys=r["keys"],kind="word"))
        if len(words)!=n: raise ValueError(f"Not enough {k} words")
        result+=words
    return sorted(result,key=order)


def run(model,records):
    folder,*extra=map(Path,str(model).split("::"))
    native=(folder/"lm.qpc").is_file()
    if extra and (native or len(extra)!=1 or not (folder/"lm_step.ort").is_file()):
        raise ValueError("Expected reference plus compact model")
    # Supply only context and keystrokes to the production input path.
    lines=[r["context"]+"\t"+r["keys"]+"\n" for r in records]
    payload="".join(lines[:16]+lines)
    with tempfile.TemporaryDirectory(dir=ROOT) as directory:
        root=Path(directory)
        res=root/"Resources"
        res.mkdir()
        smart=res/"Smart"
        if native:
            smart.symlink_to(folder.resolve(),target_is_directory=True)
        else:
            # Bring in exactly the declared artifacts. The reference run
            # must not discover a compact scorer in the cache by accident.
            smart.mkdir()
            for name in ("model.json","vocab.json","lm_step.ort"):
                (smart/name).symlink_to((folder/name).resolve(strict=True))
            if extra:
                (smart/"Compact").mkdir()
                for name in ("small.json","small.onnx","small-vocab.json"):
                    (smart/"Compact"/name).symlink_to((extra[0]/name).resolve(strict=True))
        (res/"words.bin").symlink_to(WORD_LIST.resolve())
        if not native:
            (root/"Frameworks").mkdir()
            (root/"Frameworks/libonnxruntime.dylib").symlink_to(LIB.resolve())
        exe=EXECUTABLES["native" if native else "ort"]
        p=subprocess.run([exe,root],input=payload,capture_output=True,text=True)
        if p.returncode: raise RuntimeError(f"Keystroke replay exited {p.returncode}, {p.stderr[-250:]}")
    meta=process_metrics(p.stderr)
    recorded=p.stdout.splitlines()
    warm=min(16,len(lines))
    if len(recorded)!=len(lines)+warm or len(recorded)!=meta["rows"] or min(meta["before"],meta["end"])<=0:
        raise ValueError("Keystroke count mismatch")
    out=[]
    for idx,(r,row) in enumerate(zip(records,recorded[warm:],strict=True)):
        i,a,b,e,ms,choices=row.split("\t")
        times=np.fromstring(ms,sep=" ")
        if (int(i)!=idx+warm or len(times)!=len(r["keys"]) or not np.isfinite(times).all()
            or np.min(times)<0 or int(a)>len(times) or int(b)+int(e)>int(a)):
            raise ValueError("Invalid replay row")
        page=json.loads(choices)
        place=page.index(r["target"])+1 if r["target"] in page else 0
        out.append((place,times,int(a),int(b),int(e)))
    return out,meta


def summarize(samples,results,reference):
    stats={}
    probes=np.array([r["keys"] for r in samples])
    for label in ("all","word","full"):
        mask=np.asarray([label=="all" or r["kind"]==label for r in samples])
        values=[r for r,use in zip(results,mask,strict=True) if use]
        base=np.array([r[0]==1 for r in reference])[mask]
        places,ms,attempts,busy,misses=zip(*values)
        place=np.array(places)
        times=np.concatenate(ms)
        stats[label]=dict(total=len(values),characters=len(times),top1=int((place==1).sum()),
            second=int((place==2).sum()),page=int((place>0).sum()),started=sum(attempts)-sum(busy),
            busy=sum(busy),expired=sum(misses),over6=int((times>6.).sum()),
            p50=float(np.percentile(times,50)),p95=float(np.percentile(times,95)),p99=float(np.percentile(times,99)),
            last_p95=float(np.percentile([s[-1] for s in ms],95)),delta=paired(place==1,base,probes[mask]))
    return stats


def write_numeric(path,raw):
    # Numeric, per-session records only. No context, text, or individual keys.
    arrays={}
    for name,results in raw.items():
        place,ms,jobs,busy,expired=zip(*results)
        arrays[name+"_data"]=np.asarray((place,jobs,busy,expired),dtype=np.int32).T
        arrays[name+"_ms"]=np.concatenate(ms)
    np.savez(path,**arrays)
    return sha(path)


def read_numeric(path,samples,names):
    sizes=np.array([len(r["keys"]) for r in samples])
    offsets=sizes.cumsum()[:-1]
    raw={}
    with np.load(path,allow_pickle=False) as file:
        for k in names:
            data,times=file[k+"_data"],file[k+"_ms"]
            if (data.shape!=(len(samples),4) or data.dtype!=np.int32 or np.any(data<0) or
                (data[:,0]>8).any() or (data[:,1]>sizes).any() or
                (data[:,2]+data[:,3]>data[:,1]).any() or
                times.shape!=(sizes.sum(),) or (times<0).any() or not np.isfinite(times).all()):
                raise ValueError("Invalid session data")
            raw[k]=[(rank,ms,j,b,e) for (rank,j,b,e),ms in
                    zip(data.tolist(),np.split(times,offsets),strict=True)]
    return raw


def verify(path):
    info=read(path/"typing.json")
    frozen=read(path/"frozen.json")
    source=FINAL["general"]
    models=info["models"]
    if (info["protocol"]!=frozen["typing"] or protocol()!=info["protocol"] or
        "ms" not in models or frozen["primary"] not in models or
        models!=frozen["models"] or
        info["n"]!=PER_GROUP or sha(source)!=info["source"] or info["source"]!=frozen["files"]["general"]
        or sha(path/"typing.npz")!=info["numeric"]):
        raise ValueError("Keyboard verification failed")
    samples=sample(list(rows(source)),info["n"])
    raw=read_numeric(path/"typing.npz",samples,models)
    recalculated={k:summarize(samples,v,raw["ms"]) for k,v in raw.items()}
    if recalculated!=info["report"]: raise ValueError("Keyboard totals changed")
    return info["numeric"]


def main(a):
    path=ROOT/a.name
    path.mkdir(exist_ok=True,parents=True)
    if (path/"typing.json").exists() or (path/"typing.npz").exists(): raise FileExistsError(path)
    models=dict(paths(s) for s in a.models)
    if (not 1<=len(models)<=BLOCKS or "ms" not in models or len(models)!=len(a.models)
            or any("::" in p and k!="hybrid" for k,p in models.items())):
        raise ValueError("Expected the reference, optional hybrid and native models")
    spec=dict(models=signature(models),protocol=protocol())
    source=FINAL["general"] if a.final else DEV["mixed"]
    if a.final:
        frozen=read(path/"frozen.json")
        if (spec["protocol"]!=frozen["typing"] or sha(source)!=frozen["files"]["general"]
            or sha(LIB)!=frozen["library"] or a.n!=PER_GROUP
            or frozen["models"]!=spec["models"]
            or frozen["primary"] not in models):
            raise ValueError("Frozen keyboard configuration mismatch")
    samples=sample(list(rows(source)),a.n)
    raw={k:[] for k in models}
    cold={k:[] for k in models}
    keys=list(models)
    for i,index in enumerate(np.array_split(np.arange(len(samples)),BLOCKS)):
        if not len(index): continue
        batch=[samples[j] for j in index]
        shift=i%len(keys)
        for name in keys[shift:]+keys[:shift]:
            with LoadSample() as load:
                result,meta=run(models[name],batch)
            meta["load_1m"]=load
            raw[name].extend(result)
            cold[name].append(meta)
            print(i,name,len(result),round(meta["startup_ms"],2),flush=True)
    if signature(models)!=spec["models"] or protocol()!=spec["protocol"]:
        raise ValueError("Model or test binary changed")
    report={name:summarize(samples,values,raw["ms"]) for name,values in raw.items()}
    numeric=write_numeric(path/"typing.npz",raw)
    save(path/"typing.json",dict(**spec,source=sha(source),n=a.n,report=report,cold=cold,numeric=numeric))
    if a.final: verify(path)
    print({k:v["all"] for k,v in report.items()},flush=True)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("name")
    p.add_argument("models",nargs="+")
    p.add_argument("--final",action="store_true")
    p.add_argument("--n",type=int,default=PER_GROUP)
    main(p.parse_args())
