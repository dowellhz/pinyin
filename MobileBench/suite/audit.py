"""Compare frozen replays without printing holdout or external examples."""
import csv
import json
import math
import random
import struct
import sys
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent


def bank(file):
    with file.open(encoding="utf8") as f:
        rows = list(csv.DictReader(f, delimiter="\t"))
    if not rows or len({t["id"] for t in rows}) != len(rows):
        raise ValueError(f"Invalid task IDs in {file}")
    return rows


def lexicon(file):
    data = file.read_bytes()
    magic, count = struct.unpack_from("<4sI", data)
    if magic != b"QPY1":
        raise ValueError("Unknown lexicon")
    entries = set()
    for (start,) in struct.iter_unpack("<I", data[8:8 + 4*count]):
        n, size = struct.unpack_from("<BB", data, start)
        start += 12
        key = data[start:start+n].decode()
        if not key.startswith(("{", "|", "}")):
            entries.add((key.removeprefix("~"), data[start+n:start+n+size].decode()))
    return entries


def replay(file, tasks, settled=False):
    with file.open(encoding="utf8") as f:
        records = [json.loads(line) for line in f]
    if [r["id"] for r in records] != [t["id"] for t in tasks]:
        raise ValueError(f"Wrong IDs or order in {file}")
    ranks = []
    for t, r in zip(tasks, records):
        n = len(t["keys"])
        if settled:
            valid = r.get("measurement") == "settled" and "times" not in r
        else:
            valid = (len(r.get("times", [])) == n and
                     all(math.isfinite(x) and x >= 0 for x in r["times"]))
        if not valid or not all(0 < c["consumed"] <= n and c["text"] for c in r["candidates"]):
            raise ValueError(f"Invalid record {r['id']}")
        ranks.append(next((j for j, c in enumerate(r["candidates"][:8], 1)
                           if c["consumed"] == n and c["text"] == t["target"]), 0))
    return ranks


def delta(tasks, a, b, new_entries):
    # Stratify by scenario, resampling each pair of contexts as one unit.
    groups = defaultdict(lambda: defaultdict(int))
    wins = losses = indexed = 0
    for t, old, new in zip(tasks, a, b):
        change = int(new == 1) - int(old == 1)
        groups[t["group"]][t["keys"] if t["id"].startswith("E") else t["id"]] += change
        if change == 1:
            wins += 1
            indexed += (t["keys"], t["target"]) in new_entries
        losses += change == -1
    blocks = [list(items.values()) for items in groups.values()]
    rng = random.Random(271828)
    samples = sorted(sum(sum(rng.choices(block, k=len(block))) for block in blocks)
                     for _ in range(4000))
    return dict(gains=wins, losses=losses, new_exact_index=indexed,
                pp=round(100*(wins-losses)/len(a), 2),
                ci=[round(100*samples[i]/len(a), 2) for i in (99, 3899)])


def audit(external, folders, settled=False):
    sets = [lexicon(p/"words.bin") for p in folders]
    results = {}
    for name, file in [("dev", HERE/"dev.tsv"), ("holdout", HERE/"holdout.tsv"), ("external", external)]:
        tasks = bank(file)
        ranks = [replay(p/(name+".jsonl"), tasks, settled) for p in folders]
        results[name] = dict(n=len(tasks), top1=[x.count(1) for x in ranks],
            top8=[len(x)-x.count(0) for x in ranks],
            comparisons=[delta(tasks, ranks[i], ranks[i+1], sets[i+1]-sets[i])
                         for i in range(len(folders)-1)],
            groups={k:[sum(r == 1 and t["group"] == k for t, r in zip(tasks, x)) for x in ranks]
                    for k in sorted({t["group"] for t in tasks})})
    return results


if __name__ == "__main__":
    settled = sys.argv[-1] == "--settled"
    if settled:
        sys.argv.pop()
    if len(sys.argv)<4:
        sys.exit("audit.py external.tsv old_dir new_dir [newer_dir ...]")
    print(json.dumps(audit(Path(sys.argv[1]), [Path(f) for f in sys.argv[2:]], settled),
                     ensure_ascii=False, indent=2))
