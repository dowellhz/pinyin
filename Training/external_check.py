"""One-shot Mac CPU comparison on a separate source, using frozen v2 calibration."""
import json
from pathlib import Path
import sys
from time import perf_counter
import numpy as np
import onnxruntime as ort
from compare import summarize
from reference import Reference


def run(root, source, ms):
    params=json.loads((root/"calibration.json").read_text())
    vocab=json.loads((root/"vocab.json").read_text())
    old=Reference(ms)
    opts=ort.SessionOptions()
    opts.intra_op_num_threads=2
    opts.add_session_config_entry("session.intra_op.allow_spinning","0")
    new=ort.InferenceSession(str(root/"ranker-int8.onnx"),opts,providers=["CPUExecutionProvider"])
    rows=[json.loads(s) for s in source.read_text().splitlines()]
    scores={n:np.full((len(rows),8),-np.inf,np.float32) for n in ("qp","ms")}
    gold=[]
    elapsed=[]
    for i,t in enumerate(rows):
        words=t["choices"]
        gold.append(words.index(t["target"]) if t["target"] in words else -1)
        n=len(words)
        if n<2:
            for table in scores.values():
                table[i,:n]=0.
            continue
        ctx=t["context"]
        scores["ms"][i,:n]=old.scores(ctx,words)
        start=perf_counter()
        seq=[vocab.get(c,1) for c in ctx[-23:]]+[2]
        inputs=np.zeros((n,len(seq)+max(map(len,words))),dtype=np.int64)
        inputs[:,:len(seq)]=seq
        for j,w in enumerate(words):
            inputs[j,len(seq):len(seq)+len(w)]=[vocab.get(c,1) for c in w]
        scores["qp"][i,:n]=new.run(None,{"ids":inputs})[0]
        elapsed.append(1000*(perf_counter()-start))
    stats=summarize(np.array(gold),np.full(len(rows),"external"),scores,params)["all"]
    stats.update(quantized=True, requests=len(elapsed), p95_ms=float(np.percentile(elapsed,95)))
    print(stats)
    (root/"external.json").write_text(json.dumps(stats,indent=2)+"\n")


if __name__=="__main__":
    run(*map(Path,sys.argv[1:]))
