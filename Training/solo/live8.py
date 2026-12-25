"""Run four 8M model bundles through the real QingPin keystroke path.

Each input goes through each bundle, with rotating run order and a 6 ms
ranker budget. The input path receives only committed text and pinyin.
No GUI, IME activation, clipboard, account state or individual text logs.
"""
from __future__ import annotations

import argparse
import hashlib
import os
from pathlib import Path
import re

import numpy as np

from . import keystrokes as ks
from .compare8 import check
from .measure import LIB, MS, ROOT, paired, read, rows, save, sha

SALT = "qp-8m-production-v1"
BLOCKS = 8
NAMES = ("v1", "v2", "old", "new")
# Balanced four-period sequences, followed by the same order in reverse.
SEQUENCES = [(0, 1, 3, 2), (1, 2, 0, 3), (2, 3, 1, 0), (3, 0, 2, 1)]


def select(records, n, punctuation=False):
    def ordering(row):
        return hashlib.sha256((SALT + "/" + row["id"]).encode()).digest()
    remaining = {(source, kind): n for source in ("chat", "web")
                 for kind in (("after",) if punctuation else ("full", "suffix"))}
    seen = set()
    selected = []
    for r in sorted(records, key=ordering):
        kind = "after" if punctuation else ("suffix" if r["context"] else "full")
        source = r["id"].split("/")[0]
        key = (source, kind)
        doc = r["id"].rsplit("/", 1)[0]
        if not remaining.get(key) or doc in seen:
            continue
        if (not re.fullmatch("[a-z]{1,63}", r["keys"]) or
                re.search(r"[\r\n\t\0]", r["context"]) or (punctuation and not r["context"])):
            raise ValueError("Invalid keystroke test input")
        remaining[key] -= 1
        seen.add(doc)
        selected.append({**r, "kind": kind, "source": source})
    if any(remaining.values()) or len(selected) < BLOCKS:
        raise ValueError("Insufficient distinct documents")
    return selected


def schedule():
    return [[NAMES[i] for i in seq] for seq in (SEQUENCES + SEQUENCES[::-1])]


def stats(samples, raw, monitors):
    result = {}
    kinds = sorted({r["kind"] for r in samples})
    sources = sorted({r["source"] for r in samples})
    for subset in ["all", *kinds, *sources]:
        idx = [i for i, r in enumerate(samples) if subset in ("all", r["kind"], r["source"])]
        keys = np.array([samples[i]["keys"] for i in idx])
        scores = {}
        first = {}
        for name, records in raw.items():
            place, ms, attempts, busy, expired = zip(*(records[i] for i in idx))
            first[name] = np.array(place) == 1
            times = np.concatenate(ms)
            entry = dict(total=len(place), keys=len(times), top1=int(first[name].sum()),
                         second=place.count(2), page=len(place)-place.count(0),
                         p50=float(np.median(times)), p95=float(np.percentile(times, 95)),
                         p99=float(np.percentile(times, 99)),
                         last_p95=float(np.percentile([s[-1] for s in ms], 95)),
                         attempts=sum(attempts), busy=sum(busy), expired=sum(expired),
                         over6=int((times > 6.).sum()))
            if subset == "all":
                runs = [p for p in monitors if p["name"] == name]
                entry.update(startup=float(np.median([p["startup_ms"] for p in runs])),
                             warmMiB=float(np.median([p["warm"] for p in runs])),
                             finalMiB=float(np.median([p["end"] for p in runs])))
            scores[name] = entry
        result[subset] = dict(models=scores, paired={n:paired(first["new"], v, keys)
                                                    for n, v in first.items() if n != "new"})
    return result


def measure(a):
    models = dict(v1=a.v1, v2=a.v2, old=a.old, new=a.new)
    ks.WORD_LIST = a.words
    ks.EXECUTABLES = {s:a.bin/("typing-"+s) for s in ("native", "ort")}
    def signature():
        return dict(models=check(models), source=sha(a.input), words=sha(a.words), runtime=sha(LIB),
                    code=sha(Path(__file__)), driver=sha(Path(ks.__file__)),
                    executables={b:sha(p) for b, p in ks.EXECUTABLES.items()},
                    salt=SALT, n=a.each, punctuation=a.punctuation, schedule=schedule(),
                    pause_ms=0, rank_budget_ms=6)
    proof = signature()
    if proof["source"] != a.sha:
        raise ValueError("Data does not match the sealed source")
    samples = select(rows(a.input), a.each, a.punctuation)
    extent = len(samples)
    if extent % BLOCKS:
        raise ValueError("Requested sample does not divide evenly into blocks")
    dest = a.destination
    if a.verify:
        report = read(dest/"report.json")
        if proof != read(dest/"protocol.json") or sha(dest/"traces.npz") != report["trace"]:
            raise ValueError("Inputs or traces have changed")
    else:
        dest.mkdir(exist_ok=False, parents=True)
        save(dest/"protocol.json", proof)
        records = {name:[] for name in models}
        monitors = []
        size = extent // BLOCKS
        for i, sequence in enumerate(schedule()):
            part = samples[i * size : (i + 1) * size]
            for name in sequence:
                before = os.getloadavg()[0]
                results, memory = ks.run(models[name], part)
                after = os.getloadavg()[0]
                records[name].extend(results)
                monitors.append(dict(i=i, name=name, load=[before, after], **memory))
            print("complete", i + 1, "/", BLOCKS, "load", round(after, 2), flush=True)
        if signature() != proof:
            raise ValueError("Configuration changed during keystroke run")
        trace = ks.write_numeric(dest/"traces.npz", records)
        report = dict(trace=trace, counts=stats(samples, records, monitors), runs=monitors)
        save(dest/"report.json", report)
    decoded = ks.read_numeric(dest/"traces.npz", samples, models)
    if stats(samples, decoded, report["runs"]) != report["counts"]:
        raise ValueError("Unable to reproduce keystroke scores")
    for name, v in report["counts"]["all"]["models"].items():
        print(name, v["top1"], "/", v["total"], "page", v["page"], "keys", v["keys"],
              "p95", round(v["p95"], 3), "expired", v["expired"], "busy", v["busy"])


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("input", type=Path)
    p.add_argument("destination", type=Path)
    p.add_argument("--sha", required=True)
    p.add_argument("--bin", type=Path, default=ROOT)
    p.add_argument("--words", type=Path, required=True)
    p.add_argument("--v1", type=Path, required=True)
    p.add_argument("--v2", type=Path, default=MS)
    p.add_argument("--old", type=Path, default=ROOT/"models/join8")
    p.add_argument("--new", type=Path, required=True)
    p.add_argument("--each", type=int, default=1000)
    p.add_argument("--punctuation", action="store_true")
    p.add_argument("--verify", action="store_true")
    measure(p.parse_args())
