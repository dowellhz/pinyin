"""Build the 21..64 character diagnostic from an existing research workspace.

Requires the original exclusions, filtered chat sources and two checked
byte ranges of FineWeb-2's cmn_Hani/train/000_00002.parquet. Use public8 for
the independent, fully public comparison with no research workspace.
"""
from __future__ import annotations

import argparse
from collections import Counter
from itertools import islice
import json
from pathlib import Path
import random
import re

from .boundary_data import held, REVISED
from .data import (CONVERT, NOISE, PERSONAL, PRIVATE, SOURCES, documents, dump,
                   pinyin, pools, read, rows, save, sha)

RUNS = re.compile(r"[一-鿿，。？！：；、]{23,}")
HAN = re.compile(r"[一-鿿]{2,}")
MARK = re.compile("[，。？！：；、]")
PUNCT = str.maketrans("!?,.:;", "！？，。：；")
SEED = 886130
PREFIX = "284d8831371f550feea4e44e02e7bd0e0b2f5e9eb9b24649e544192b0bdf1d62"
TAIL = "2c782f045e4e2d0156eb7776d0c24af325f775d6b974a003bac546ef0c6847ce"


def samples(raw, source, rng):
    parts = [t.replace(" ", "") for t in json.loads(raw)] if source == "chat" else [raw]
    for part in parts:
        if PERSONAL.search(part):
            continue
        for segment in RUNS.finditer(part.translate(PUNCT)):
            text = segment[0]
            for word in HAN.finditer(text):
                start = max(word.start(), 21)
                length = min(rng.randint(2, 6), word.end() - start)
                if length < 2:
                    continue
                if rng.random() > .36:
                    start = rng.randint(start, word.end()-length)
                chunk = text[max(0, start-64):start+length]
                if REVISED.search(chunk) or NOISE.search(chunk):
                    continue
                converted = CONVERT.convert(chunk)
                if len(converted) != len(chunk) or any(p in converted for p in PRIVATE):
                    continue
                yield converted[:-length], converted[-length:]


def third_shard(src):
    import pyarrow as pa
    import pyarrow.parquet as pq
    if sha(src/"prefix") != PREFIX or sha(src/"tail") != TAIL:
        raise ValueError("Use the original 160 MiB prefix and 16 MiB footer range")
    tail = (src/"tail").read_bytes()
    length = int.from_bytes(tail[-8:-4], "little")
    meta = pq.read_metadata(pa.BufferReader(b"PAR1"+tail[-8-length:]))
    reader = pq.ParquetFile(src/"prefix", metadata=meta)
    columns = ["language", "text", "id", "language_score", "minhash_cluster_size"]
    for batch in reader.iter_batches(row_groups=range(73), batch_size=256, columns=columns,
                                     use_threads=False):
        for doc in batch.to_pylist():
            if (doc["language"] == "cmn" and doc["language_score"] >= .90
                    and doc["minhash_cluster_size"] <= 10):
                yield doc["id"], doc["text"][:4000]


def reserve(fresh, punct, web_ranges, target):
    if target.exists():
        raise FileExistsError(target)
    texts, docs = held(fresh)
    for name, info in read(punct/"sealed.json").items():
        path = punct/(name+".jsonl")
        if sha(path) != info["sha"]:
            raise ValueError("Punctuation holdout changed")
        for row in rows(path):
            docs.add(row["id"].rsplit("/", 1)[0])
            texts.add(MARK.sub("", row["context"]+row["target"]))
    groups = {}
    tags = set()
    for source, (start, end) in SOURCES.items():
        rng = random.Random(SEED)
        items = groups[source] = []
        records = third_shard(web_ranges) if source == "web" else documents(source, start, end)
        for sid, raw in records:
            doc = source+"/"+sid
            if doc in docs:
                continue
            options = list(islice(samples(raw, source, rng), 30))
            rng.shuffle(options)
            for ctx, gold in options:
                clean = MARK.sub("", ctx+gold)
                if len(clean) < 19 or clean in texts:
                    continue
                key = "".join(pinyin(ctx+gold)[-len(gold):])
                if not re.fullmatch("[a-z]{1,63}", key) or (ctx[-20:], key) in tags:
                    continue
                tags.add((ctx[-20:], key))
                texts.add(clean)
                docs.add(doc)
                items.append(dict(id=doc+"/long", context=ctx, target=gold, keys=key))
                break
            if len(items) >= 24000:
                break
        print("reserved", source, len(items), flush=True)

    count = min(map(len, groups.values()))
    if count < 1000:
        raise ValueError("Need a larger disjoint reserve")
    target.mkdir(parents=True, exist_ok=False)
    result = {}
    rng = random.Random(SEED)
    datasets = {"dev": [], "blind": []}
    for items in groups.values():
        rng.shuffle(items)
        datasets["dev"].extend(items[:count//3])
        datasets["blind"].extend(items[count//3:count])
    for role, items in datasets.items():
        rng.shuffle(items)
        table = pools(dict.fromkeys(row["keys"] for row in items))
        hist = Counter()
        for row in items:
            row["choices"] = table[row["keys"]]
            hist[len(row["context"])//10] += 1
        path = target/(role+".jsonl")
        dump(path, items)
        result[role] = dict(n=len(items), sha=sha(path), lengths=hist,
                            docs=len({row["id"] for row in items}))
        print(role, result[role], flush=True)
    clipped = target/"matched.jsonl"
    dump(clipped, [dict(r, context=r["context"][-20:]) for r in datasets["blind"]])
    save(target/"sealed.json", dict(sets=result, seed=SEED, code=sha(Path(__file__)),
                                    prefix=PREFIX, tail=TAIL, clipped=sha(clipped)))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fresh", type=Path, help="Output of solo.holdout8")
    parser.add_argument("punct", type=Path, help="Output of solo.boundary_data")
    parser.add_argument("web_ranges", type=Path, help="Directory containing prefix and tail")
    parser.add_argument("target", type=Path)
    a = parser.parse_args()
    reserve(a.fresh, a.punct, a.web_ranges, a.target)
