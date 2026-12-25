"""Seal fresh end-to-end test inputs without consulting any dictionary or ranker."""
import gzip
import json
import random
import re
import argparse
from collections import Counter, defaultdict
from pathlib import Path

import ahocorasick
import numpy as np
from .data import (BASE, OUT, OLD, SCALE, PRIVATE, SOURCES, CONVERT, CLEAN, NOISE, PERSONAL,
                       CUT, documents, pinyin, prior, dump, save, rows, read, sha, number)
from .pack_rank import START, CTX, SIZE, SLOTS, WIDTH
from .sentences import validation, fixed

SEED = 795117
N = 7500


def reserve():
    blocked, docs = prior()
    for file in sorted(OUT.glob("*.jsonl")) + [SCALE/"bench/test.jsonl"]:
        for row in rows(file):
            if "target" in row:
                blocked.add(row.get("context", "") + row["target"])
            if "id" in row:
                docs.add(row["id"].rsplit("/", 1)[0])
    for gen in (validation, fixed):
        for row in gen():
            blocked.add(row["context"] + row["target"])
            docs.add(row["id"].rsplit("/", 1)[0])
    found, signatures = {}, set()
    for source, (first, last) in SOURCES.items():
        rng = random.Random(SEED)
        count = Counter()
        for sid, raw in documents(source, first, last):
            doc = source + "/" + sid
            if doc in docs:
                continue
            parts = [t.replace(" ", "") for t in json.loads(raw)] if source == "chat" else [raw]
            clauses = []
            for part in parts:
                for item in CUT.split(part):
                    frag = item.strip(" “”“”‘’（）《》")
                    if CLEAN.fullmatch(frag) and not NOISE.search(frag) and not PERSONAL.search(frag):
                        clauses.append(frag)
            rng.shuffle(clauses)
            for frag in clauses:
                text = CONVERT.convert(frag)
                if not CLEAN.fullmatch(text) or text in blocked or text in found or any(p in text for p in PRIVATE):
                    continue
                v = number("qp8-fresh-1/" + doc)
                kind = "full" if v % 2 else "suffix"
                if kind == "full" and len(text) > 18:
                    continue
                n = len(text) if kind == "full" else min(len(text) - 2, 2 + (v // 2) % 5)
                key = "".join(pinyin(text)[-n:])
                signature = text[:-n][-20:], key
                if signature in signatures or not re.fullmatch("[a-z]{1,63}", key):
                    continue
                signatures.add(signature)
                found[text] = dict(id=doc+"/fresh", keys=key, context=text[:-n], target=text[-n:])
                docs.add(doc)
                count[kind] += 1
                break
            if min(count["full"], count["suffix"]) >= 34000:
                break
        print("available", source, count, flush=True)
    return found


def filter_ranking(found):
    valid = {row["id"].rsplit("/", 1)[0] for row in found.values()}
    for parent in (BASE/"data-v1", OLD):
        for r in rows(parent/"train.jsonl"):
            found.pop(r["context"]+r["target"], None)
            valid.discard(r["id"].rsplit("/", 1)[0])
    files = sorted((SCALE/"parts").glob("p*.tsv.gz"))
    assert len(files) == 10
    for file in files:
        assert sha(file) == read(file.with_name(file.name.split(".")[0]+".json"))["sha256"]
        with gzip.open(file, "rt") as f:
            for line in f:
                uid, ctx, _, target, _ = line.rstrip("\n").split("\t", 4)
                valid.discard(uid.rsplit("/", 1)[0])
                found.pop(ctx+target, None)
        print("candidate shard", file.name, len(valid), flush=True)
    for t, r in list(found.items()):
        if r["id"].rsplit("/", 1)[0] not in valid:
            found.pop(t)
    chars = read(OUT/"vocab.json")["tokens"]
    for part in ("p11", "p12", "p13"):
        file = OUT/"rank"/(part+".npy.gz")
        meta = read(OUT/"rank"/(part+".meta.json"))
        assert sha(file) == meta["sha_gz"]
        with gzip.open(file, "rb") as f:
            data = np.frombuffer(f.read(), "<i2").reshape(-1, SIZE)
        assert len(data) == meta["rows"] and np.all(data[:, 2] == 1)
        labels, idx = data[:, 0], np.arange(len(data))
        lens = data[idx, 4+labels]
        gold = data[:, START+CTX:].reshape(-1, SLOTS, WIDTH)[idx, labels]
        for tokens, k in zip(gold, lens, strict=True):
            found.pop("".join(chars[i] for i in tokens[:k]), None)
        del data, labels, lens, gold
        print("sentence labels", part, len(found), flush=True)


def filter_raw(found):
    ids = {s:chr(i) for i, s in enumerate(read(OUT/"vocab.json")["tokens"])}
    matcher = ahocorasick.Automaton()
    for text in found:
        encoded = "".join(ids.get(c, "\1") for c in text)
        if "\1" not in encoded:
            matcher.add_word(encoded, text)
    matcher.make_automaton()
    sources = []
    for folder in (OUT/"train", OUT/"extra/train"):
        for p in sorted(folder.glob("*.json")):
            file = p.with_suffix(".u16.gz")
            meta = read(p)
            assert sha(file) == meta["sha"] and meta["vocab"] == sha(OUT/"vocab.json")
            sources.append(meta["sha"])
            with gzip.open(file, "rb") as f:
                stream = f.read().decode("utf-16-le")
            for _, text in matcher.iter(stream):
                found.pop(text, None)
            if len(sources) % 10 == 0:
                print("raw shards", len(sources), len(found), flush=True)
    assert len(sources) == 75
    return sources


def create(folder):
    folder.mkdir(parents=True, exist_ok=False)
    found = reserve()
    dump(folder/"reserve.jsonl", found.values())
    filter_ranking(found)
    dump(folder/"filtered.jsonl", found.values())
    sources = filter_raw(found)
    groups = defaultdict(list)
    for r in found.values():
        groups[r["id"].split("/")[0] + ("-suffix" if r["context"] else "-full")].append(r)
    sizes = {k:len(v) for k, v in groups.items()}
    print("groups", sizes, flush=True)
    assert len(groups) == 4 and min(sizes.values()) >= N
    rng = random.Random(SEED)
    for g in groups.values():
        rng.shuffle(g)
    # Only include an additional disjoint set if all four groups are large enough.
    tests = {}
    for index, name in enumerate(("fresh", "reserve-next")):
        if min(sizes.values()) < N*(index+1):
            break
        selected = []
        for k in sorted(groups):
            selected.extend(groups[k][index*N:(index+1)*N])
        rng.shuffle(selected)
        assert len(set(r["id"] for r in selected)) == len(selected)
        dst = folder/(name+".jsonl")
        dump(dst, selected)
        tests[name] = sha(dst)
    save(folder/"sealed.json", dict(seed=SEED, each=N, available=sizes, sha=tests, raw=sources,
                                    script=sha(Path(__file__))))
    print("sealed", tests)


def build_fixed(folder):
    """Build a pool only after the input record selection has been sealed."""
    from .data import pools
    path = folder/"fresh.jsonl"
    if sha(path) != read(folder/"sealed.json")["sha"]["fresh"]:
        raise ValueError("Holdout changed")
    records = list(rows(path))
    choices = pools(dict.fromkeys(r["keys"] for r in records))
    target = folder/"fixed.jsonl"
    if target.exists():
        raise FileExistsError(target)
    dump(target, (dict(r, choices=choices[r["keys"]]) for r in records))
    print("fixed", len(records), sha(target))


def development(folder, out):
    """Keep only public development examples on the training host."""
    path = folder/"dev.jsonl"
    if sha(path) != read(folder/"sealed.json")["dev"]["sha"]:
        raise ValueError("Development data changed")
    if out.exists():
        raise FileExistsError(out)
    records = []
    for row in rows(path):
        fields = {k:row[k] for k in ("context", "target", "choices")}
        if any(secret in fields["context"]+fields["target"] or
               any(secret in word for word in fields["choices"]) for secret in PRIVATE):
            raise ValueError("Review personal exclusions before exporting development data")
        records.append(fields)
    out.parent.mkdir(exist_ok=True, parents=True)
    dump(out, records)
    print("development", len(records), sha(out))


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("folder", type=Path)
    action = p.add_mutually_exclusive_group()
    action.add_argument("--fixed", action="store_true")
    action.add_argument("--development", type=Path)
    a = p.parse_args()
    if a.fixed:
        build_fixed(a.folder)
    elif a.development:
        development(a.folder, a.development)
    else:
        create(a.folder)
