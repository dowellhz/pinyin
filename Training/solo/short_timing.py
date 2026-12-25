"""Replay frozen short-word inputs with the production Session and 6 ms deadline.

Only the scorer sees labels. Each build runs once on each block, rotating
the order across blocks. The JSON report contains no text or keystrokes.
"""
import argparse
from itertools import permutations
import json
import math
import os
from pathlib import Path
import re
import subprocess

import numpy as np

from MobileBench.suite.audit import replay
from .short_eval import LABELS, digest

BLOCK = 100


def payload(tasks):
    return "".join(t["context"] + "\t" + t["keys"] + "\n" for t in tasks)


def parse(line, idx, task):
    last, a, b, c, raw, page = line.split("\t")
    row, last_a, last_b, last_c = map(int, last.split(","))
    waits = tuple(map(int, (a, b, c)))
    final = last_a, last_b, last_c
    times = list(map(float, raw.split()))
    options = json.loads(page)
    if (row != idx or len(times) != len(task["keys"]) or
            any(t < 0 or not math.isfinite(t) for t in times) or
            not isinstance(options, list) or len(options) > 8 or
            not all(isinstance(s, str) for s in options)):
        raise ValueError("Invalid keystroke count, times or candidates")
    # Busy and expired are mutually exclusive for a single attempt.
    for (n, busy, expired), limit in ((final, 1), (waits, len(times)),
                                      (tuple(x-y for x, y in zip(waits, final)), len(times)-1)):
        if min(n, busy, expired) < 0 or busy + expired > n or n > limit:
            raise ValueError("Inconsistent ranking wait counters")
    # Empty strings deliberately keep the place of partial candidates.
    rank = options.index(task["target"])+1 if task["target"] in options else 0
    return rank, times, waits, final


def run(executable, contents, tasks):
    p = subprocess.run([executable, contents, "--last-wait"], input=payload(tasks),
                       text=True, capture_output=True, check=True, timeout=480)
    meta = json.loads(p.stderr)
    memory = meta["end"]
    if meta["rows"] != len(tasks) or not math.isfinite(memory) or memory <= 0:
        raise ValueError("Incomplete keystroke replay or missing footprint")
    return [parse(line, i, t) for i, (line, t) in
            enumerate(zip(p.stdout.splitlines(), tasks, strict=True))], memory


def summarize(observed, expected, memory):
    ranks, times, waits, last = zip(*observed)
    ms = np.concatenate(times)
    realtime = np.array(ranks) == 1
    settled = np.array(expected) == 1
    if len(realtime) != len(settled):
        raise ValueError("Mismatched sample counts")
    return dict(n=len(ranks), keys=len(ms), top1=ranks.count(1), top8=len(ranks)-ranks.count(0),
                settled_top1=expected.count(1), settled_top8=len(expected)-expected.count(0),
                lost=int(sum(settled & ~realtime)), gained=int(sum(realtime & ~settled)),
                ms=np.percentile(ms, [50, 95, 99]).tolist(), over6=int(sum(ms > 6)),
                attempts=np.sum(waits, axis=0).tolist(), finals=np.sum(last, axis=0).tolist(),
                end_mib=float(np.median(memory)))


def signature(exe, contents, reference):
    folder = contents / "Resources"
    files = ("words.bin", "Smart/lm.qpc", "Smart/vocab.json", "short.qps",
             "pairs.qpl", "name-scores.json")
    resources = {f: digest(folder/f) for f in files if (folder/f).is_file()}
    if not all(f in resources for f in files[:3]):
        raise ValueError("A native build with its own lexicon and model is required")
    return dict(executable=digest(exe), reference=digest(reference), resources=resources)


def measure(labels, engines):
    checksum = digest(labels)
    if checksum not in LABELS.values():
        raise ValueError("Expected frozen short_eval labels")
    with labels.open(encoding="utf8") as f:
        tasks = [json.loads(line) for line in f]
    config = {}
    for name, exe, contents, ref in engines:
        if name in config or not re.fullmatch("[a-zA-Z0-9_-]+", name):
            raise ValueError("Choose distinct build names")
        config[name] = Path(exe).resolve(), Path(contents), Path(ref)
    if not 1 <= len(config) <= 3:
        raise ValueError("Specify one to three builds")
    proof = {k: signature(*v) for k, v in config.items()}
    for file in ("words.bin", "Smart/lm.qpc", "Smart/vocab.json"):
        if len({x["resources"][file] for x in proof.values()}) != 1:
            raise ValueError(f"Different base resource: {file}")
    gold = {k: replay(ref, tasks, settled=True) for k, (_, _, ref) in config.items()}
    orders = list(permutations(config))
    results = {k: [] for k in config}
    memory = {k: [] for k in config}
    load = []
    for i in range(0, len(tasks), BLOCK):
        part = tasks[i:i+BLOCK]
        for name in orders[i // BLOCK % len(orders)]:
            exe, root, _ = config[name]
            load.append(os.getloadavg()[0])
            rows, mib = run(exe, root, part)
            results[name].extend(rows)
            memory[name].append(mib)
    if digest(labels) != checksum or proof != {k: signature(*v) for k, v in config.items()}:
        raise ValueError("Inputs changed during measurement")
    return dict(labels=checksum, builds=proof, orders=orders, block=BLOCK,
                load=np.percentile(load, [50, 95, 99]).tolist(),
                results={k: summarize(results[k], gold[k], memory[k]) for k in config})


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("labels", type=Path)
    cli.add_argument("--engine", nargs=4, action="append", required=True,
                     metavar=("NAME", "TYPING", "CONTENTS", "SETTLED"))
    args = cli.parse_args()
    print(json.dumps(measure(args.labels, args.engine), indent=2, allow_nan=False))
