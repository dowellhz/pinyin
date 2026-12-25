"""Paired 8M candidate-scoring comparison. Runner receives no labels.

Run on an existing evaluation pool, including MSIME's unmodified 2..12
candidate pools. Never truncate candidates to the IME's eight display slots.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import subprocess

import numpy as np

from .measure import LIB, MS, ROOT, LoadSample, paired, process_metrics, read, rows, save, sha, signature

EXTERNAL = "35990c99d6365f22c87b002e8c5405472e4763fa5fdc0886265fff9733266079"
REFERENCES = {
    "v1": ("ceeb3a8def8ed00277063146121fe1ce152eba34006c23844a1c0c0ed188bad4",
           "eb7ccb2fd2153906ce131891aeaa04cc1092aeb9a22eeb9543aa206443ee7ba5"),
    "v2": ("e036febfb8f7bdf941f1637be127ff539ea95b937a4c2a27f4c6ab897138fc6c",
           "33e2b903a0d576730488864a007e67d518d8c7123572e6f4f77a80487fb5eda5"),
}
VOCAB = "d7fb2e70de9f0c2c65b822a8fbf604655bfef6d0dcd8f1975d73f1cd5ea7f038"


def check(models):
    stamps = signature(models)
    for name, files in stamps.items():
        if name in REFERENCES:
            if ((files["lm_step.ort"], files["model.json"]) != REFERENCES[name]
                    or files["vocab.json"] != VOCAB):
                raise ValueError("Unexpected MSIME weights")
        else:
            config = read(models[name]/"model.json")
            if (config.get("size") != "8m" or config.get("parameters") != 7905280
                    or config.get("quantization") != "int8-weights-fp16-matmul"):
                raise ValueError("Expected QingPin 8M INT8")
    return stamps


def load(path):
    external = sha(path) == EXTERNAL
    samples = []
    for r in rows(path):
        if external:
            source = r["source"]
            samples.append(dict(context=r["context"], target=r["gold"], choices=r["candidates"],
                                group=source+"/"+str(r["unit"]), source=source, level=r["level"],
                                style=r["style"], seen=bool(r.get("seen_in"))))
        else:
            samples.append(dict(context=r["context"], target=r["target"], choices=r["choices"],
                                group=r["keys"], source=r["id"].split("/")[0],
                                level="suffix" if r["context"] else "full", style="full", seen=False))
    if not samples or any(not isinstance(r["context"], str) or not isinstance(r["target"], str)
                           or not r["target"] or not isinstance(r["choices"], list)
                           or not all(isinstance(w, str) and w for w in r["choices"])
                           or len(set(r["choices"])) != len(r["choices"]) or
                           len(r["choices"]) > 32 for r in samples):
        raise ValueError("Invalid candidate arrays")
    if external and (len(samples) != 6317 or any(r["target"] not in r["choices"]
                    or not 2 <= len(r["choices"]) <= 12 for r in samples)):
        raise ValueError("Incomplete public benchmark")
    return samples


def replay(binary, models, data, clip=0):
    if clip < 0:
        raise ValueError("Invalid context limit")
    payload = "".join(json.dumps({"context":r["context"][-clip:], "choices":r["choices"]},
                                 ensure_ascii=False)+"\n" for r in data)
    with LoadSample() as load:
        p = subprocess.run([binary, LIB, *models.values()], input=payload, capture_output=True, text=True)
    if p.returncode:
        raise RuntimeError(f"Scorer exited {p.returncode}, {p.stderr[-180:]}")
    meta = process_metrics(p.stderr)
    if meta["rows"] != len(data):
        raise ValueError("Incomplete replay")
    t = np.zeros((len(data), len(models)), dtype=np.float64)
    scores = np.full((len(data), len(models), max(1, max(len(r["choices"]) for r in data))), -np.inf, np.float32)
    for i, (line, row) in enumerate(zip(p.stdout.splitlines(), data, strict=True)):
        index, *blocks = line.split("\t")
        if int(index) != i or len(blocks) != len(models):
            raise ValueError("Row order changed")
        for j, block in enumerate(blocks):
            values = np.fromstring(block, sep=" ")
            if len(values) != len(row["choices"])+1 or not np.isfinite(values).all() or values[0] < 0:
                raise ValueError("Invalid scores or timing")
            t[i, j] = values[0]
            scores[i, j, :len(values)-1] = values[1:]
    return scores, t, dict(meta, load=load)


def metrics(data, names, scores, times, primary):
    if (not data or len(set(names)) != len(names) or primary not in names
            or times.shape != (len(data), len(names)) or scores.ndim != 3
            or scores.shape[:2] != times.shape or scores.shape[2] < 1
            or not np.isfinite(times).all() or (times < 0).any()):
        raise ValueError("Measurements do not match rows and models")
    gold = np.array([r["choices"].index(r["target"]) if r["target"] in r["choices"] else -1 for r in data])
    contexts = np.array([len(r["context"]) for r in data])
    sizes = np.array([len(r["choices"]) for r in data])
    valid = np.arange(scores.shape[2])[None, None, :] < sizes[:, None, None]
    if (sizes.max() > scores.shape[2] or
            not np.where(valid, np.isfinite(scores), np.isneginf(scores)).all()):
        raise ValueError("Invalid or missing candidate scores")
    cluster = np.array([r["group"] for r in data])
    masks = {"all":np.ones(len(data), bool), "with":contexts > 0, "without":contexts == 0,
             "long-context":contexts > 20, "short-context":(contexts <= 20) & (contexts > 0),
             "answer-present":gold >= 0, "answer-second":gold == 1,
             "no-reported-overlap":np.array([not r["seen"] for r in data])}
    for feature in ("level", "style", "source"):
        v = np.array([r[feature] for r in data])
        for key in np.unique(v):
            masks[f"{feature}/{key}"] = v == key
    for source in ("chat", "web"):
        for level in ("full", "suffix"):
            if "source/"+source in masks and "level/"+level in masks:
                masks[source+"/"+level] = masks["source/"+source] & masks["level/"+level]
    if "source/gov" in masks:
        masks["dialogue"] = ~masks["source/gov"]
    order = np.argsort(-scores, axis=2, kind="stable")
    winners = order[:, :, 0] == gold[:, None]
    result = {}
    for name, mask in masks.items():
        if not mask.any():
            continue
        target = gold[mask]
        results = {}
        for j, model in enumerate(names):
            ok = winners[mask, j]
            top3 = (order[mask, j, :3] == target[:, None]).any(1)
            measured = times[mask & (sizes >= 2), j]
            results[model] = dict(top1=int(ok.sum()), top3=int(top3.sum()), improved=int((ok & (target != 0)).sum()),
                                  lost=int((~ok & (target == 0)).sum()), timed=len(measured))
            if len(measured):
                results[model].update(p50=float(np.median(measured)), p95=float(np.percentile(measured, 95)),
                                      p99=float(np.percentile(measured, 99)), over6=int((measured>6).sum()))
        result[name] = dict(n=int(mask.sum()), base=int((target==0).sum()), recall=int((target>=0).sum()),
                            models=results, paired={k:paired(winners[mask,names.index(primary)], winners[mask,j],
                                                           cluster[mask]) for j,k in enumerate(names) if k!=primary})
    return result


def compare(path, binary, models, dest, primary="new", clip=0):
    stamps = dict(input=sha(path), model=check(models), exe=sha(binary), library=sha(LIB),
                  primary=primary, clip=clip, runner=sha(Path(__file__)))
    dest.mkdir(parents=True, exist_ok=False)
    save(dest/"protocol.json", stamps)
    data = load(path)
    scores, times, process = replay(binary, models, data, clip)
    if sha(path) != stamps["input"] or check(models) != stamps["model"] or sha(binary) != stamps["exe"]:
        raise ValueError("Evaluation inputs changed during replay")
    counts = metrics(data, list(models), scores, times, primary)
    np.savez(dest/"traces.npz", names=list(models), scores=scores, times=times)
    save(dest/"report.json", dict(stamps, counts=counts, process=process, trace=sha(dest/"traces.npz")))
    for k in ("all","with","without","long-context","answer-present","level/clause","level/word","dialogue","source/gov"):
        if k in counts:
            row = counts[k]
            print(k, row["n"], {n:v["top1"] for n,v in row["models"].items()}, flush=True)


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("input", type=Path)
    p.add_argument("destination", type=Path)
    p.add_argument("--v1", required=True, type=Path)
    p.add_argument("--v2", default=MS, type=Path)
    p.add_argument("--binary", default=ROOT/"replay", type=Path)
    p.add_argument("--old", default=ROOT/"models/join8", type=Path)
    p.add_argument("--new", required=True, type=Path)
    p.add_argument("--clip", default=0, type=int)
    a = p.parse_args()
    compare(a.input, a.binary, {"v1":a.v1, "v2":a.v2, "old":a.old, "new":a.new}, a.destination, clip=a.clip)
