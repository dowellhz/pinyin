"""Export a standalone CPU prototype; does not replace the input method graph."""
import hashlib
import json
from pathlib import Path
import sys
import time

import numpy as np
import torch
import onnxruntime as ort
from onnxruntime.quantization import quantize_dynamic, QuantType
from ranker import Ranker, batch


def run(root, data):
    torch.set_num_threads(2)
    ort.disable_telemetry_events()
    cfg=json.loads((root/"selected.json").read_text())
    pt=root/cfg["checkpoint"]
    if hashlib.sha256(pt.read_bytes()).hexdigest()!=cfg["sha256"]:
        raise ValueError("Checkpoint digest mismatch")
    ckpt=torch.load(pt,map_location="cpu",weights_only=True)
    model=Ranker()
    model.load_state_dict(ckpt["model"])
    model.eval()
    samples=[]
    with (data/"valid.jsonl").open() as f:
        for line in f:
            t=json.loads(line)
            if len(t["choices"])<2:
                continue
            t["target"]=t["choices"][0]
            ids=batch([t],ckpt["vocab"])[0]
            samples.append(ids)
            if len(samples)==512:
                break
    fp=root/"ranker-fp32.onnx"
    q=root/"ranker-int8.onnx"
    torch.onnx.export(model,(samples[0],),str(fp),input_names=["ids"],output_names=["scores"],
                      dynamic_axes={"ids":{0:"batch",1:"sequence"},"scores":{0:"batch"}},
                      opset_version=17,dynamo=False)
    quantize_dynamic(str(fp),str(q),weight_type=QuantType.QInt8,op_types_to_quantize=["MatMul","Gather"])
    options=ort.SessionOptions()
    options.intra_op_num_threads=2
    options.add_session_config_entry("session.intra_op.allow_spinning","0")
    full=ort.InferenceSession(str(fp),options,providers=["CPUExecutionProvider"])
    quant=ort.InferenceSession(str(q),options,providers=["CPUExecutionProvider"])
    for ids in samples[:10]:
        np.testing.assert_allclose(full.run(None,{"ids":ids.numpy()})[0],model(ids).detach().numpy(),
                                   atol=.001,rtol=.001)
    (root/"vocab.json").write_text(json.dumps(ckpt["vocab"],ensure_ascii=False))
    agreement=0
    times=[]
    for ids in samples:
        feed={"ids":ids.numpy()}
        expected=full.run(None,feed)[0]
        start=time.perf_counter()
        actual=quant.run(None,feed)[0]
        times.append((time.perf_counter()-start)*1000)
        if not np.isfinite(actual).all():
            raise ValueError("Nonfinite CPU scores")
        prior=cfg["weight"]*np.log(np.arange(len(actual))+1)
        agreement+=int(np.argmax(expected-prior)==np.argmax(actual-prior))
    stats=dict(n=len(times),bytes=q.stat().st_size,fp_top1_agreement=agreement,
               p50_ms=float(np.median(times)),p95_ms=float(np.percentile(times,95)))
    print(stats)
    (root/"cpu.json").write_text(json.dumps(stats,indent=2)+"\n")


if __name__=="__main__":
    run(Path(sys.argv[1]),Path(sys.argv[2]))
