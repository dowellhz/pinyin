"""Trace exported Mac files to this experiment's checkpoints and audited candidate shards."""
from __future__ import annotations

from pathlib import Path

import numpy as np

from .audit import rank_data
from .measure import heldout_signatures, read, sha, rows
from .training import checkpoint

CONFIG={"tiny":("8m","int4"),"eight":("8m","int8"),"four":("16m","int4"),"sixteen":("16m","int8")}


def check_inputs(ck, manifests):
    used=ck["inputs"]
    opts=ck["args"]
    shards=list(map(str,opts["shards"]))
    if not 0<=ck["step"]<=opts["steps"] or len(shards)!=len(set(shards)) or opts["batch"]<1:
        raise ValueError("Invalid selected step or duplicate shard")
    remaining=ck["step"]
    count=0
    expected={}
    for epoch,shard in enumerate(shards):
        if remaining==0: break
        if shard not in manifests: raise ValueError("Invalid training source")
        item=manifests[shard]
        expected[shard]=item["sha"]
        batch=opts["batch"]
        steps=min(remaining,(item["rows"]+batch-1)//batch)
        n=item["rows"]
        if steps*batch<n and n%batch:
            # plan() first shuffles all samples, then shuffles the list of
            # batches. A partial checkpoint can include the short batch.
            gen=np.random.default_rng(opts["seed"]+epoch)
            gen.permutation(n)
            lengths=[batch]*(n//batch)+[n%batch]
            gen.shuffle(lengths)
            count+=sum(lengths[:steps])
        else:
            count+=min(n,steps*batch)
        remaining-=steps
    if used!=expected or remaining or count!=ck["total"]:
        raise ValueError("Selected checkpoint is inconsistent with its training data")
    return expected


def trace(root,models):
    """Follow development winners or completed boundary runs. Keep training text out."""
    data=rank_data(root)
    if (root/"join-audit.json").is_file() and (root/"rank/p13.json").is_file():
        proof=read(root/"join-audit.json")
        extra=read(root/"rank/p13.json")
        if (proof["files"]!=heldout_signatures() or proof["rank"]!=extra["sha_gz"] or
            proof["rank"]!=sha(root/"rank/p13.npy.gz") or extra["vocab"]!=sha(root/"vocab.json")):
            raise ValueError("Unverified boundary examples")
        data["13"]=extra
    common=read(root/"checkpoints/fit8/summary.json")
    vocab=sha(root/"vocab.json")
    sources={sha(p):p for p in sorted((root/"checkpoints").glob("join*/latest.pt"))}
    sources.update({sha(p):p for p in sorted((root/"checkpoints").glob("*/best.pt"))})
    nodes={}
    exports={}
    def visit(key):
        if key in nodes: return nodes[key]
        if key not in sources: raise ValueError("Missing source checkpoint")
        path=sources[key]
        folder=path.parent
        ck=checkpoint(path)
        args=ck["args"]
        if ck["vocab"]!=vocab or args["run"]!=folder.name:
            raise ValueError("Unexpected vocabulary or checkpoint")
        curve=list(rows(folder/"valid.jsonl"))
        if path.name=="latest.pt":
            if args["shards"]!=[13] or ck["step"]!=args["steps"]:
                raise ValueError("Expected a complete boundary run")
            point=curve[-1]
        else:
            point=max(curve,key=lambda r:r["quality"])
        if any(ck[k]!=v for k,v in point.items()): raise ValueError("Development score mismatch")
        node=dict(run=args["run"],size=args["size"],valid=point,trajectory=sha(folder/"valid.jsonl"),
                  checkpoint=path.name)
        if node["run"] in ("avg8","avg16"):
            width=node["size"].removesuffix("m")
            parent=root/"checkpoints"/("base" if width=="8" else "wide")
            new=root/"checkpoints"/("extend"+width)
            if ck["sources"][:2]!=[sha(p/"best.pt") for p in (parent,new)]:
                raise ValueError("Unexpected pretraining runs")
            node.update(stage="pretrain",sources=ck["sources"])
        else:
            used=check_inputs(ck,data)
            parent=visit(ck["source"])
            if parent["size"]!=args["size"] or parent["stage"]=="calibration":
                raise ValueError("Unexpected parent")
            node.update(parent=ck["source"],shards=used,options=args)
            if "block_scales" in ck:
                node.update(stage="calibration")
            else:
                summary=read(folder/"summary.json")
                for k in ("args","source","teacher","vocab"):
                    if summary[k]!=ck[k]: raise ValueError("Ranking summary mismatch")
                stage="ranking"
                if args["shards"]==[13]:
                    stage="boundary"
                    if (parent["stage"]!="ranking" or summary["total"]!=data["13"]["rows"] or
                        summary["inputs"]!={"13":data["13"]["sha"]}):
                        raise ValueError("Incomplete boundary experiment")
                elif any(summary[k]!=common[k] for k in ("order","total","steps","inputs")):
                    raise ValueError("Different ranking data")
                node.update(stage=stage,summary=sha(folder/"summary.json"),order=summary["order"])
                teacher=ck.get("teacher")
                if teacher:
                    ref=visit(teacher)
                    if ref["size"]!="16m" or ref["stage"]!="ranking":
                        raise ValueError("Expected a local full-precision teacher")
                    node.update(teacher=teacher)
        nodes[key]=node
        return node

    for tag,value in models.items():
        directory=Path(value)
        if not (directory/"lm.qpc").exists(): continue
        meta=read(directory/"model.json")
        if tag in CONFIG and (meta["size"],meta["quantization"].split("-")[0])!=CONFIG[tag]:
            raise ValueError("Model label does not match width and quantization")
        node=visit(meta["source"])
        if (meta["size"]!=node["size"] or meta["vocabulary"]!=vocab or
            meta["graph"]!=sha(directory/"lm.qpc") or vocab!=sha(directory/"vocab.json") or
            node["stage"]=="calibration" and not meta["quantization"].startswith("int4-")):
            raise ValueError("Inconsistent export")
        exports[tag]=meta
    if not exports: raise ValueError("Missing independent models")
    return dict(checkpoints=nodes,exports=exports)
