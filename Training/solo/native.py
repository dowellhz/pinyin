"""Export per-output-channel INT8 or grouped INT4 for the Mac CPU scorer."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import shutil
import struct

import numpy as np
import torch

from .model import LM, LAYERS, POS, SIZES, VOCAB, MAX_CTX
from .modern_model import MODERN_LAYERS, MODERN_MAX_CTX, MODERN_POS, MODERN_SIZES, simulate_modern_int8_inplace
from .training import digest, load_model, checkpoint
from .int4 import quantize4, pack4

ROOT=Path("build/qp-train/solo")
QUANT={8:"int8-weights-fp16-matmul",4:"int4-block64-fp16-matmul"}


def quantize(x):
    weights=x.detach().cpu().numpy()
    scale=np.maximum(np.abs(weights).max(axis=1)/127,1.e-10).astype("<f4")
    values=(weights/scale[:,None]).round().clip(-127,127).astype(np.int8)
    return scale,values


def scale_map(lm,ckpt,bits):
    grid=checkpoint(ckpt).get("block_scales")
    if grid is None: return {}
    if bits!=4: raise ValueError("Use --bits 4 for a calibrated INT4 checkpoint")
    params={name:layer for name,layer in lm.named_modules()
            if layer is lm.emb or isinstance(layer,torch.nn.Linear)}
    if set(params)!=set(grid): raise ValueError("Incomplete scale map")
    return {layer:grid[name] for name,layer in params.items()}


def packed(lm,out,bits=8,grid=None):
    if getattr(lm, "arch", "") == "qpcaus06":
        if bits != 8 or grid:
            raise ValueError("ModernLM QPCAUS06 uses symmetric 8-bit export")
        dim, ff_dim, _, _ = MODERN_SIZES[lm.size]
        out.write(struct.pack("<8s6I", b"QPCAUS06", dim, ff_dim, MODERN_LAYERS, MODERN_POS, VOCAB, MODERN_MAX_CTX))

        def floats_m(t):
            x = t.detach().cpu().float().numpy().astype("<f4", copy=False)
            if not np.isfinite(x).all():
                raise ValueError("Nonfinite weights")
            out.write(x.tobytes())

        def matrix_m(weight, transpose_codes):
            scale, values = quantize(weight)
            if not np.isfinite(scale).all() or np.any(scale <= 0):
                raise ValueError("Invalid scales")
            payload = np.ascontiguousarray(values.T if transpose_codes else values)
            out.write(scale.tobytes())
            out.write(payload.tobytes())

        matrix_m(lm.emb.weight, transpose_codes=False)
        floats_m(lm.bias)
        for blk in lm.layers:
            floats_m(blk.attn_norm.weight)
            matrix_m(blk.qkv.weight, transpose_codes=True)
            floats_m(blk.q_norm.weight)
            floats_m(blk.k_norm.weight)
            matrix_m(blk.proj.weight, transpose_codes=True)
            floats_m(blk.ffn_norm.weight)
            matrix_m(blk.gate_up.weight, transpose_codes=True)
            matrix_m(blk.down.weight, transpose_codes=True)
        floats_m(lm.out_norm.weight)
        return

    d,h=SIZES[lm.size]
    tag={4:b"QPCAUS04",8:b"QPCAUS01"}[bits]
    out.write(struct.pack("<8s6I",tag,d,h,LAYERS,POS,VOCAB,MAX_CTX))

    def floats(t):
        x=t.detach().cpu().numpy().astype("<f4",copy=False)
        if not np.isfinite(x).all(): raise ValueError("Nonfinite weights")
        out.write(x.tobytes())

    def norm(layer):
        floats(layer.weight)
        floats(layer.bias)

    def matrix(layer):
        if bits==4:
            scale,values=quantize4(layer.weight,(grid or {}).get(layer))
            payload=pack4(values)
        else:
            scale,values=quantize(layer.weight)
            payload=values.T if hasattr(layer,"bias") else values
        if not np.isfinite(scale).all() or np.any(scale<=0): raise ValueError("Invalid scales")
        out.write(scale.tobytes())
        out.write(payload.tobytes())
        if hasattr(layer,"bias"): floats(layer.bias)

    matrix(lm.emb)
    floats(lm.pos.weight)
    floats(lm.bias)
    for layer in lm.layers:
        norm(layer.attn_ln)
        matrix(layer.qkv)
        matrix(layer.proj)
        norm(layer.ffn[0])
        matrix(layer.ffn[1])
        matrix(layer.ffn[3])
    norm(lm.out_ln)


def simulate(lm,bits=8,grid=None):
    """Apply identical weight rounding in Torch for parity tests."""
    if getattr(lm, "arch", "") == "qpcaus06":
        if bits != 8:
            raise ValueError("ModernLM QPCAUS06 uses 8-bit simulation")
        return simulate_modern_int8_inplace(lm)
    with torch.no_grad():
        for module in lm.modules():
            if module is not lm.emb and not isinstance(module,torch.nn.Linear): continue
            scale,values=(quantize4(module.weight,(grid or {}).get(module)) if bits==4 else quantize(module.weight))
            if module is not lm.emb: scale=scale.astype("<f2")
            simulated=torch.from_numpy(values*scale.astype(np.float32)[:,None]).reshape(module.weight.shape)
            if module is not lm.emb: simulated=simulated.half().float()
            module.weight.copy_(simulated)
    return lm


def export(ckpt,out,root=ROOT,bits=8):
    if out.resolve() in {root.resolve(), Path(__file__).resolve().parents[2]/"Resources/Smart"}:
        raise ValueError("Use an export directory separate from the vocabulary and bundled weights")
    torch.set_num_threads(2)
    lm=load_model(ckpt,root/"vocab.json").eval()
    out.mkdir(parents=True,exist_ok=True)
    graph=out/"lm.qpc"
    grids=scale_map(lm,ckpt,bits)
    tmp=out/"lm.qpc.tmp"
    with tmp.open("wb") as f: packed(lm,f,bits,grids)
    tmp.replace(graph)
    shutil.copyfile(root/"vocab.json",out/"vocab.json")
    shutil.copyfile(Path(__file__).with_name("NOTICE"),out/"NOTICE")
    credit = root/"LCCC-LICENSE"
    if not credit.is_file():
        credit = root.parent/"data-v2/LCCC-LICENSE"
    shutil.copyfile(credit, out/"LCCC-LICENSE")
    ctx_chars = MODERN_MAX_CTX if getattr(lm, "arch", "") == "qpcaus06" else MAX_CTX
    meta=dict(format="qingpin-native-v1",size=lm.size,parameters=sum(p.numel() for p in lm.parameters()),
              context_chars=ctx_chars,vocabulary=digest(root/"vocab.json"),graph=digest(graph),
              graph_bytes=graph.stat().st_size,quantization=QUANT[bits],source=digest(ckpt),version=1)
    (out/"model.json").write_text(json.dumps(meta,indent=2)+"\n")
    print(out,meta["graph_bytes"],meta["graph"])


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("ckpt",type=Path)
    p.add_argument("out",type=Path)
    p.add_argument("--root",type=Path,default=ROOT)
    p.add_argument("--bits",type=int,choices=sorted(QUANT),default=8)
    a=p.parse_args()
    export(a.ckpt,a.out,a.root,a.bits)
