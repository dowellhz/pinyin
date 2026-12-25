"""Recompute paired accuracy with MSIME's separate context pass on a locked pool.

All three or four model score arrays come from ONNX Runtime or Accelerate on
the Mac. Keep timing in its original run. Never combine two timings measured
with different runtimes, workloads or background load into one comparison.
"""
from __future__ import annotations

import argparse
from pathlib import Path

import numpy as np

from .compare8 import check, load, metrics, replay
from .measure import LIB, MS, ROOT, read, save, sha


def trace(folder, expected, models, cached):
    info = read(folder/"report.json")
    path = folder/"traces.npz"
    if info["trace"] != sha(path) or info.get("pool" if cached else "input") != expected:
        raise ValueError("Mismatched scores or pool")
    if not cached and info.get("clip") != 0:
        raise ValueError("A clipped context is a separate diagnostic")
    stamps = info["models" if cached else "model"]
    if any(stamps[name] != model for name, model in models.items()):
        raise ValueError("Wrong model in trace")
    with np.load(path, allow_pickle=False) as f:
        names = f["names"].tolist()
        if names != list(stamps) or f["scores"].shape[1] != len(names):
            raise ValueError("Trace order differs from protocol")
        scores = f["scores"][:, [names.index(n) for n in models]]
    return scores, {k:info[k] for k in ("trace", "progressive", "version", "code", "runner", "exe") if k in info}


def accuracy(data, names, scores):
    results = metrics(data, names, scores, np.zeros(scores.shape[:2]), "new")
    for group in results.values():
        for model in group["models"].values():
            for k in ("timed", "p50", "p95", "p99", "over6"):
                model.pop(k, None)
    return results


def compare(source, expected, dest, models, cached, binary, local=None, single=None):
    if sha(source) != expected:
        raise ValueError("Data differs from sealed input")
    stamps = check(models)
    if list(models) != ["v1", "v2", "old", "new"]:
        raise ValueError("Run two references and two QingPin builds")
    protocol = dict(input=expected, models=stamps, exe=sha(binary), runtime=sha(LIB), code=sha(Path(__file__)))
    data = load(source)
    reference, protocol["cached"] = trace(cached, expected, {k:stamps[k] for k in ("v1", "v2")}, True)
    if single:
        together, protocol["single"] = trace(single, expected, stamps, False)
    elif local:
        together, protocol["single"] = trace(local, expected, {k:stamps[k] for k in ("v1","v2","old")}, False)
    else:
        together = None
    dest.mkdir(exist_ok=False, parents=True)
    save(dest/"protocol.json", protocol)
    if single:
        native = together[:, 2:]
    else:
        run = {"new": models["new"]} if local else {k:models[k] for k in ("old", "new")}
        native, ms, process = replay(binary, run, data)
        save(dest/"native.json", process)
        np.savez(dest/"native.npz", names=list(run), scores=native, times=ms)
        if local:
            native = np.concatenate([together[:, 2:3], native], axis=1)
    if sha(source) != expected or sha(binary) != protocol["exe"] or check(models) != stamps:
        raise ValueError("Inputs changed during replay")
    compare_cached = np.concatenate([reference, native], axis=1)
    names = list(models)
    counts = accuracy(data, names, compare_cached)
    report = dict(counts=counts, protocol=protocol)
    if together is not None:
        joint = np.concatenate([together[:, :2], native], axis=1)
        report["unified"] = accuracy(data, names, joint)
    np.savez(dest/"traces.npz", names=names, scores=compare_cached)
    report["trace"] = sha(dest/"traces.npz")
    save(dest/"report.json", report)
    for subset in ("all", "with", "without", "answer-present", "dialogue", "source/gov"):
        if subset in counts:
            c = counts[subset]
            print(subset, c["n"], {k:b["top1"] for k, b in c["models"].items()}, flush=True)


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("input", type=Path)
    p.add_argument("destination", type=Path)
    p.add_argument("--sha", required=True)
    p.add_argument("--cached", required=True, type=Path, help="cached8 output for this exact pool")
    source = p.add_mutually_exclusive_group()
    source.add_argument("--local", type=Path, help="Reuse only v1, v2 and old from an earlier joint run")
    source.add_argument("--single", type=Path, help="Reuse all four models from a matching joint run")
    p.add_argument("--v1", required=True, type=Path)
    p.add_argument("--v2", type=Path, default=MS)
    p.add_argument("--binary", type=Path, default=ROOT/"replay")
    p.add_argument("--old", type=Path, default=ROOT/"models/join8")
    p.add_argument("--new", required=True, type=Path)
    a = p.parse_args()
    compare(a.input, a.sha, a.destination, dict(v1=a.v1, v2=a.v2, old=a.old, new=a.new),
            a.cached, a.binary, local=a.local, single=a.single)
