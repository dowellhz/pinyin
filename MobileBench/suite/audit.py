"""Compare frozen replays without printing holdout or external examples."""
import csv
import json
import math
import random
import struct
import sys
from collections import defaultdict
from itertools import product
from pathlib import Path

HERE = Path(__file__).resolve().parent


def bank(file):
    with file.open(encoding="utf8") as f:
        rows = list(csv.DictReader(f, delimiter="\t"))
    if not rows or len({t["id"] for t in rows}) != len(rows):
        raise ValueError(f"Invalid task IDs in {file}")
    return rows


def short_entries(file, targets):
    """Expand the index only for requested targets. This measures coverage, not rank."""
    data = file.read_bytes()
    if len(data) < 16:
        raise ValueError("Truncated short index")
    magic, sounds, groups, words = struct.unpack_from("<4sIII", data)
    base = 16 + 8*(sounds + groups)
    if (magic != b"QPS1" or not 0 < sounds <= 26*63 or not 0 < groups <= words <= 1_000_000
            or len(data) != base + 12*words):
        raise ValueError("Invalid short index")

    def decode(value):
        text = ""
        while value:
            text = chr(96 + (value & 31)) + text
            value >>= 5
        if not text.isalpha() or not text.isascii() or len(text) > 6:
            raise ValueError("Invalid syllable")
        return text

    lookup = {}
    for code, slot in struct.iter_unpack("<II", data[16:16+8*sounds]):
        s = decode(code)
        if not 0 < slot < 64 or (s[0], slot) in lookup:
            raise ValueError("Invalid syllable slot")
        lookup[s[0], slot] = s
    starts = list(struct.iter_unpack("<II", data[16+8*sounds:base]))
    if starts[0][1] != 0:
        raise ValueError("Invalid first group")
    starts.append((0, words))
    for (code, i), (_, end) in zip(starts, starts[1:]):
        key = decode(code)
        if not 2 <= len(key) <= 4 or not i < end <= min(i+4096, words):
            raise ValueError("Invalid short group")
        for offset in range(base+12*i, base+12*end, 12):
            slots, chars = struct.unpack_from("<I8s", data, offset)
            word = chars.decode("utf-16-le").rstrip("\0")
            if targets is not None and word not in targets:
                continue
            if len(word) != len(key):
                raise ValueError("Invalid short word")
            choices = []
            for j, letter in enumerate(key):
                s = lookup.get((letter, (slots >> (6*j)) & 63))
                if not s:
                    raise ValueError("Missing syllable")
                choices.append((letter, s))
            for spelling in product(*choices):
                yield "".join(spelling), word


def lexicon(file, targets=None):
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
            word = data[start+n:start+n+size].decode()
            if targets is None or word in targets:
                entries.add((key.removeprefix("~"), word))
    index = file.with_name("short.qps")
    if index.is_file():
        entries.update(short_entries(index, targets))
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
    banks = {"dev": bank(HERE/"dev.tsv"), "holdout": bank(HERE/"holdout.tsv"), "external": bank(external)}
    targets = {t["target"] for tasks in banks.values() for t in tasks}
    sets = [lexicon(p/"words.bin", targets) for p in folders]
    results = {}
    for name, tasks in banks.items():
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
