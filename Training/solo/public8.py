"""Run the public MSIME ctx-v1 pool with both references and the bundled 8M.

On Apple Silicon macOS, from the repository root with PYTHONPATH=Training:.
Use --download once. All reference data stays under the ignored build/smart/.
Subsequent runs check hashes and run without network access or an active IME.
"""
from __future__ import annotations

import argparse
from pathlib import Path
import subprocess
import tempfile

import numpy as np
import onnxruntime as ort

from Tools import smart
from . import cached8, paired8
from .compare8 import EXTERNAL, REFERENCES, VOCAB, check, load, replay
from .measure import LIB, MS, read, save, sha

UPSTREAM = "metasequoiaime/chinese-ime-lm"
REVISION = "b51c40196a962b1242addc0744b23ff945e75e93"
V1 = smart.CACHE / "ms-v1"
POOL = smart.CACHE / "ctx-v1/pool.jsonl"
LIB_SHA = "d306d2bc768540766c7ed8a1e0ff05d2870c77a934ebeee4a7bafa1b732ef299"


def prepare(download):
    offline = not download
    base = f"https://github.com/{UPSTREAM}/releases/download/rerank-v1/rerank-6x256"
    for file, suffix, digest in (("lm_step.ort", "ort", REFERENCES["v1"][0]),
                                ("model.json", "model.json", REFERENCES["v1"][1]),
                                ("vocab.json", "vocab.json", VOCAB)):
        smart.fetch("ms-v1/" + file, base + "." + suffix, digest, offline)
    v2 = smart.MODEL
    for name, digest in v2["files"].items():
        url = f"https://huggingface.co/{v2['id']}/resolve/{v2['revision']}/{name}"
        smart.fetch("ms/" + name, url, digest, offline)
    smart.fetch("ctx-v1/pool.jsonl",
                f"https://raw.githubusercontent.com/{UPSTREAM}/{REVISION}/eval/sentences-ctx-v1/pool.jsonl",
                EXTERNAL, offline)
    archive = smart.fetch("ort.tgz", f"https://github.com/microsoft/onnxruntime/releases/download/"
                          f"v1.23.2/{smart.ORT}.tgz", smart.ARCHIVE_SHA, offline)
    runtime = smart.CACHE / smart.ORT
    if not runtime.exists():
        with tempfile.TemporaryDirectory(dir=smart.CACHE) as temp:
            subprocess.run(["tar", "-xzf", archive, "-C", temp], check=True)
            (Path(temp)/smart.ORT).rename(runtime)
    if sha(LIB) != LIB_SHA:
        raise ValueError("Wrong ONNX Runtime library in build/smart")
    return check({"v1": V1, "v2": MS, "new": smart.DEFAULT})


def run(out, download=False):
    if Path.cwd() != smart.DEFAULT.parents[1]:
        raise ValueError("Run this command at the repository root")
    if out.exists():
        raise FileExistsError(out)
    if ort.__version__ != "1.23.2":
        raise ValueError("Install Training/requirements-eval8.txt first")
    smart.default_files(smart.DEFAULT)
    stamps = prepare(download)
    out.mkdir(parents=True, exist_ok=False)
    subprocess.run(["bash", "Training/solo/compile.sh", out/"runner"], check=True)
    binary = out/"runner/replay"
    protocol = dict(input=EXTERNAL, models=stamps, exe=sha(binary),
                    runtime=sha(LIB), revision=REVISION, wrapper=sha(Path(__file__)))
    save(out/"protocol.json", protocol)
    data = load(POOL)
    native, ms, process = replay(binary, {"new": smart.DEFAULT}, data)
    np.savez(out/"native.npz", names=["new"], scores=native, times=ms)
    save(out/"native.json", process)
    cached8.compare(POOL, V1, MS, out/"references", progressive=False)
    reference, protocol["cached"] = paired8.trace(
        out/"references", EXTERNAL, {name:stamps[name] for name in ("v1", "v2")}, True)
    if (sha(POOL) != EXTERNAL or sha(binary) != protocol["exe"] or sha(LIB) != LIB_SHA
            or check({"v1":V1, "v2":MS, "new":smart.DEFAULT}) != stamps):
        raise ValueError("Evaluation inputs changed")
    scores = np.concatenate([reference, native], axis=1)
    counts = paired8.accuracy(data, list(stamps), scores)
    np.savez(out/"traces.npz", names=list(stamps), scores=scores)
    save(out/"report.json", dict(counts=counts, protocol=protocol, trace=sha(out/"traces.npz")))
    for subset in ("all", "with", "without", "dialogue", "source/gov"):
        row = counts[subset]
        print(subset, row["n"], {name:v["top1"] for name,v in row["models"].items()})


def verify(out):
    """Recompute the metrics from saved scores without executing any model."""
    expected = read(Path(__file__).with_name("results8.json"))
    pool = expected["fixed_pool"]["external"]
    report = read(out/"report.json")
    protocol = report["protocol"]
    if any(stamp != EXTERNAL for stamp in (sha(POOL), protocol["input"], pool["pool_sha256"])):
        raise ValueError("Public test pool checksum mismatch")
    stamps = check({"v1": V1, "v2": MS, "new": smart.DEFAULT})
    if stamps != protocol["models"] or any(
            files.get("lm.qpc", files.get("lm_step.ort")) != expected["model_sha256"][name]
            for name, files in stamps.items()):
        raise ValueError("Model files differ from the public comparison")
    trace = out/"traces.npz"
    if sha(trace) != report["trace"]:
        raise ValueError("Saved score checksum mismatch")
    with np.load(trace, allow_pickle=False) as data:
        if data["names"].tolist() != list(stamps):
            raise ValueError("Unexpected model order")
        counts = paired8.accuracy(load(POOL), list(stamps), data["scores"])
    mismatches = []
    for key, reference in [("all", pool), *pool["subsets"].items()]:
        current, saved = counts[key], report["counts"][key]
        if (any(current[k] != saved[k] for k in ("n", "base", "recall", "models"))
                or current["n"] != reference["n"] or current["recall"] != reference["recall"]):
            raise ValueError(f"Saved counts do not match the score trace for {key}")
        for name, values in current["models"].items():
            for metric in ("top1", "top3"):
                want = reference["models"][name][metric]
                if values[metric] != want:
                    mismatches.append(f"{key}/{name}/{metric}: {values[metric]} vs {want}")
        for name, values in current["paired"].items():
            for metric in ("wins", "losses"):
                if values[metric] != saved["paired"][name][metric]:
                    raise ValueError(f"Saved pairs do not match the score trace for {key}")
                want = reference["new_minus"][name][metric]
                if values[metric] != want:
                    mismatches.append(f"{key}/{name}/{metric}: {values[metric]} vs {want}")
    if mismatches:
        raise ValueError("Differences from results8.json (local vs recorded)\n" + "\n".join(mismatches))
    print(f"Verified {pool['n']} rows and {len(pool['subsets'])} public subsets from the saved scores")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="New score directory, or existing one with --verify")
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--download", action="store_true", help="Fetch pinned upstream files if absent")
    action.add_argument("--verify", action="store_true", help="Check previous scores against results8.json offline")
    args = parser.parse_args()
    if args.verify:
        verify(args.output)
    else:
        run(args.output, args.download)
