"""Check native logits against direct, isolated Torch candidate evaluation."""
from __future__ import annotations
import argparse
import json
from pathlib import Path
import subprocess
import tempfile

import numpy as np
import torch

from .export import PROBES
from .measure import DEV, BINARY, LIB, rows, read, sha, save
from .native import simulate, ROOT, QUANT, scale_map
from .training import dense, load_model, vocabulary, fields


def native(folder,queries,*,error=False):
    encoded="".join(json.dumps(dict(context=c,choices=w),ensure_ascii=False)+"\n" for c,w in queries)
    p=subprocess.run([BINARY,LIB,folder],input=encoded,text=True,capture_output=True)
    if error:
        if p.returncode!=3: raise AssertionError((p.returncode,p.stderr[-300:]))
        return
    if p.returncode: raise ValueError((p.returncode,p.stderr[-400:]))
    actual=[]
    for i,((ctx,words),line) in enumerate(zip(queries,p.stdout.splitlines(),strict=True)):
        idx,values=line.split("\t")
        scores=np.fromstring(values,sep=" ")[1:]
        assert int(idx)==i and len(scores)==len(words)
        actual.append(scores)
    return actual


def corrupt(folder):
    with tempfile.TemporaryDirectory(dir=ROOT) as tmp:
        out=Path(tmp)
        m=read(folder/"model.json")
        for name in ("lm.qpc","vocab.json","model.json"):
            (out/name).write_bytes((folder/name).read_bytes())
        q=[("空",["门","格"])]
        (out/"lm.qpc").write_bytes((out/"lm.qpc").read_bytes()[:128])
        native(out,q,error=True)
        m["graph"]=sha(out/"lm.qpc")
        save(out/"model.json",m)
        native(out,q,error=True)
        (out/"lm.qpc").write_bytes((folder/"lm.qpc").read_bytes())
        m["graph"]=sha(out/"lm.qpc")
        original_graph=(folder/"lm.qpc").read_bytes()
        # Also reject a structurally invalid file with a matching digest.
        corrupted=bytearray(original_graph)
        if m["quantization"]==QUANT[4]:
            corrupted[32:34]=b"\x00\x00"
        else:
            corrupted[32:36]=b"\x00\x00\x80\x7f"
        (out/"lm.qpc").write_bytes(corrupted)
        save(out/"model.json",dict(m,graph=sha(out/"lm.qpc")))
        native(out,q,error=True)
        (out/"lm.qpc").write_bytes(original_graph)
        save(out/"model.json",dict(m,quantization="unsupported"))
        native(out,q,error=True)
        save(out/"model.json",m)
        original=(out/"vocab.json").read_bytes()
        tokens=read(out/"vocab.json")
        tokens["tokens"][35]=tokens["tokens"][34]
        save(out/"vocab.json",tokens)
        native(out,q,error=True)
        m["vocabulary"]=sha(out/"vocab.json")
        save(out/"model.json",m)
        native(out,q,error=True)
        (out/"vocab.json").write_bytes(original)
        (out/"model.json").write_text("[]")
        native(out,q,error=True)


@torch.inference_mode()
def check(folder,ckpt,count):
    torch.set_num_threads(3)
    meta=read(folder/"model.json")
    assert meta["source"]==sha(ckpt)
    bits={v:k for k,v in QUANT.items()}[meta["quantization"]]
    lm=load_model(ckpt,folder/"vocab.json").eval()
    quantized=simulate(lm,bits,scale_map(lm,ckpt,bits))
    ids=vocabulary(folder/"vocab.json")
    queries=[(c,w) for c,w in PROBES if len(w)>1]
    queries.extend([("独立上下文",["字"+chr(0x4e00+i) for i in range(32)]),
                    ("前"*20,["候"+"重"*22+chr(0x4e00+i) for i in range(32)]),
                    ("",["上","三","商","伤","尚","赏","闪","山"]),
                    ("我们测试",["未知字符","龿","的","你好","重试"])])
    for r in rows(DEV["mixed"]):
        if len(r["choices"])>1: queries.append((r["context"],r["choices"]))
        if len(queries)>=count: break
    outputs=native(folder,queries)
    reversed_scores=native(folder,[(c,w[::-1]) for c,w in queries[:80]])
    for a,b in zip(outputs,reversed_scores):
        np.testing.assert_allclose(a,b[::-1],atol=.002,rtol=.0002)
    errors=[]
    predictions=[]
    for start in range(0,len(queries),64):
        group=queries[start:start+64]
        examples=[fields(c,s,ids) for c,words in group for s in words]
        width=max(len(c)+len(w)-1 for c,w in examples)
        seq,mask=dense(examples,width,"cpu")
        vals=quantized.sparse_scores(seq,mask).numpy()
        offset=0
        for i,(_,words) in enumerate(group):
            expected=vals[offset:offset+len(words)]
            actual=outputs[start+i]
            errors.extend(np.abs(expected-actual))
            predictions.append(actual.argmax()==expected.argmax())
            offset+=len(words)
    err=np.array(errors)
    summary=dict(groups=len(queries),scores=len(err),mean_abs=float(err.mean()),p99=float(np.percentile(err,99)),
                 max_abs=float(err.max()),agreement=float(np.mean(predictions)))
    print(summary,flush=True)
    if (summary["agreement"]<.98 or summary["p99"]>.12 or summary["max_abs"]>.7
        or not np.isfinite(err).all()):
        raise ValueError("Excessive native drift")
    corrupt(folder)
    print("Candidate reversal and corrupt-resource handling passed",flush=True)
    return summary


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("folder",type=Path)
    p.add_argument("ckpt",type=Path)
    p.add_argument("--count",type=int,default=1024)
    a=p.parse_args()
    check(a.folder,a.ckpt,a.count)
