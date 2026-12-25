"""Export independent models for the native replay and the offline app build."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import shutil
import time

import numpy as np
import onnx
import onnxruntime as ort
from onnxruntime.quantization import quantize_dynamic, QuantType
import torch

from .model import BranchScorer, BOS, MAX_CTX
from .training import load_model, vocabulary, digest, dense, fields

ROOT=Path("build/qp-train/solo")
NAMES=("nodes","positions","visible","steps","candidates","lengths")
SHAPES=({0:"nodes_n"},{0:"nodes_n"},{0:"nodes_n",1:"nodes_n"},
        {0:"count",1:"width"},{0:"count",1:"width"},{0:"count"})
AXES={**dict(zip(NAMES,SHAPES)), "scores":{0:"count"}}
PROBES=[
    ("",["好"]),
    ("",["我","你","他","请","有","嗯","对","为","啥"]),
    ("我的手机",["丢了","丢","到了","掉了"]),
    ("看看这段",["代码如何优化","代码如果优化","代码如何优化呢","的"]),
    ("现在病毒发生了",["变异","编译","便衣"]),
    ("测试"*28,["很长的词"*6,"很长的词组","短","测试词"]),
    ("前缀",["共享前缀"+c for c in "一二三四五六七八九十"]),
    ("中国",["人民银行","人人民银","人","人民","人民银","仁民","任命","人名"]),
]


def pack(ctx, words, ids):
    nodes=[BOS]
    parents=[-1]
    positions=[0]
    for c in ctx[-MAX_CTX:]:
        parents.append(len(nodes)-1)
        positions.append(len(nodes))
        nodes.append(ids.get(c,1))
    root=len(nodes)-1
    lengths=np.asarray([len(w) for w in words],np.int64)
    if not 1<=len(words)<=32 or lengths.min()<1 or lengths.max()>24:
        raise ValueError("Invalid group")
    cand=np.zeros((len(words),int(lengths.max())),np.int64)
    steps=np.zeros_like(cand)
    edges={}
    for i,word in enumerate(words):
        parent=root
        for j,c in enumerate(word):
            tok=ids.get(c,1)
            steps[i,j]=parent
            cand[i,j]=tok
            if j+1==len(word): break
            edge=parent,tok
            if edge not in edges:
                edges[edge]=len(nodes)
                positions.append(positions[parent]+1)
                nodes.append(tok)
                parents.append(parent)
            parent=edges[edge]
    n=len(nodes)
    if n>192: raise ValueError("Tree too large")
    visible=np.eye(n,dtype=bool)
    for i,p in enumerate(parents):
        if p>=0: visible[i]|=visible[p]
    return dict(zip(NAMES,[np.array(nodes,np.int64),np.array(positions,np.int64),visible,steps,cand,lengths]))


def tensors(inputs):
    return tuple(torch.from_numpy(inputs[k]) for k in NAMES)


def session(path, threads=1):
    ort.disable_telemetry_events()
    o=ort.SessionOptions()
    o.intra_op_num_threads=threads
    o.inter_op_num_threads=1
    o.enable_cpu_mem_arena=False
    o.add_session_config_entry("session.intra_op.allow_spinning","0")
    return ort.InferenceSession(str(path),o,providers=["CPUExecutionProvider"])


@torch.inference_mode()
def verify(lm, ids, path=None, quant=False, speed=False):
    scorer=BranchScorer(lm).eval()
    runner=session(path,2) if path is not None else None
    errors=[]
    queries=[]
    for ctx,words in PROBES:
        inputs=pack(ctx,words,ids)
        batch=[fields(ctx,w,ids) for w in words]
        seq,mask=dense(batch,max(len(a)+len(b)-1 for a,b in batch),"cpu")
        original=lm.sparse_scores(seq,mask)
        tree=scorer(*tensors(inputs))
        torch.testing.assert_close(tree,original,atol=1e-5,rtol=1e-5)
        if runner:
            out=runner.run(["scores"],inputs)[0]
            np.testing.assert_equal(out.shape,(len(words),))
            if not np.all(np.isfinite(out)): raise ValueError("Nonfinite results")
            errors.extend(np.abs(out-tree.numpy()))
            if not quant:
                np.testing.assert_allclose(out,tree.numpy(),atol=1e-4,rtol=5e-5)
        queries.append(inputs)
    if not runner: return
    info=dict(mean_error=float(np.mean(errors)),max_error=float(np.max(errors)))
    if speed:
        times=[]
        for i in range(520):
            inputs=queries[i%len(queries)]
            t=time.perf_counter_ns()
            runner.run(["scores"],inputs)
            if i>=40: times.append((time.perf_counter_ns()-t)*1e-6)
        info["probe_ms"]=np.percentile(times,[50,95]).tolist()
    return info


def export(ck, out, root=ROOT, types=("s8",), speed=False):
    torch.set_num_threads(2)
    vocab=root/"vocab.json"
    lm=load_model(ck,vocab).eval()
    ids=vocabulary(vocab)
    output=out/"float"
    output.mkdir(parents=True,exist_ok=True)
    fp=output/"lm.onnx"
    example=pack(*PROBES[-1],ids)
    verify(lm,ids)
    torch.onnx.export(BranchScorer(lm).eval(),tensors(example),str(fp),input_names=list(NAMES),
                      output_names=["scores"],dynamic_axes=AXES,opset_version=17,
                      do_constant_folding=True,dynamo=False)
    onnx.checker.check_model(str(fp))
    for q in ("float",*types):
        folder=out/q
        folder.mkdir(parents=True,exist_ok=True)
        graph=folder/"lm.onnx"
        if q!="float":
            quantize_dynamic(str(fp),str(graph),op_types_to_quantize=["MatMul","Gather"],
                     per_channel=q.endswith("-pc"),weight_type=QuantType.QInt8 if q.startswith("s") else QuantType.QUInt8,
                     extra_options={"MatMulConstBOnly":True})
            onnx.checker.check_model(str(graph))
        info=verify(lm,ids,graph,q!="float",speed)
        shutil.copyfile(vocab,folder/"vocab.json")
        shutil.copyfile(Path(__file__).with_name("NOTICE"),folder/"NOTICE")
        shutil.copyfile(root.parent/"data-v2/LCCC-LICENSE",folder/"LCCC-LICENSE")
        meta=dict(format="qingpin-causal-v1",size=lm.size,parameters=sum(p.numel() for p in lm.parameters()),
                  context_chars=MAX_CTX,vocabulary=digest(vocab),graph=digest(graph),graph_bytes=graph.stat().st_size,
                  quantization=q,source=digest(ck),version=1)
        (folder/"model.json").write_text(json.dumps(meta,indent=2)+"\n")
        print(folder,meta["graph_bytes"],info,flush=True)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("ckpt",type=Path)
    p.add_argument("out",type=Path)
    p.add_argument("--root",type=Path,default=ROOT)
    p.add_argument("--types",nargs="*",choices=["s8","u8","s8-pc","u8-pc"],default=["s8"])
    p.add_argument("--speed",action="store_true")
    a=p.parse_args()
    export(a.ckpt,a.out,a.root,a.types,a.speed)
