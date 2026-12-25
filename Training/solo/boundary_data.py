"""Held-out punctuation and training streams for a single 8M model.

The historic training stream removed all punctuation. Keep natural edges
between Chinese clauses, representing separators with the existing UNK id.
No new vocabulary entries, synthetic quotations or external model outputs.
"""
from __future__ import annotations
import argparse
from collections import Counter, defaultdict
import gzip
import json
from pathlib import Path
import random
import re
import time

import ahocorasick
import xxhash

from .data import (BASE, OUT, PRIVATE, ROOT, SOURCES, SRC, CHAT, SHA, NOISE, PERSONAL, CONVERT,
                   documents, dump, number, pinyin, pools, prior, read, rows, save, sha)
from .preprocess import transforms
from .extension import REVISED

SEED = 817461
HAN = r"[一-鿿]"
EDGE = re.compile(r"([一-鿿]{2,})([，。？！：；、,.:;?!]+)(?=[一-鿿]{2,})")
AFTER = re.compile(r"[一-鿿]{2,}")
PUNCT = str.maketrans(",.:;?!", "，。：；？！")
MASK = 2**29-1


def edges(fragment):
    for m in EDGE.finditer(fragment):
        q = AFTER.match(fragment, m.end())
        yield m[1][-20:], m[2][-1].translate(PUNCT), q[0][:24]


def held(root):
    texts, excluded = prior()
    for path in sorted(OUT.glob("*.jsonl")):
        for r in rows(path):
            if "target" in r:
                texts.add(r.get("context", "") + r["target"])
            if "id" in r:
                excluded.add(r["id"].rsplit("/", 1)[0])
    for name, digest in read(root/"sealed.json")["sha"].items():
        f = root/(name+".jsonl")
        if sha(f) != digest:
            raise ValueError("Evaluation input changed")
        for r in rows(f):
            texts.add(r["context"]+r["target"])
            excluded.add(r["id"].rsplit("/", 1)[0])
    for item in (ROOT/"Tests/RankingCases.tsv").read_text().splitlines():
        if item and item[0] != "#":
            _,ctx,_,t = item.split("\t")
            texts.add(t)
            if ctx != "-":
                texts.add(ctx+t)
    return texts, excluded


def reserve(root, dest):
    dest.mkdir(parents=True, exist_ok=False)
    texts, excluded = held(root)
    rng = random.Random(SEED)
    found = defaultdict(list)
    seen = set()
    for source, (first, last) in SOURCES.items():
        for sid, raw in documents(source, first, last):
            doc = source+"/"+sid
            if doc in excluded:
                continue
            parts = [t.replace(" ", "") for t in json.loads(raw)] if source == "chat" else [raw]
            options = [edge for s in parts for edge in edges(s)]
            rng.shuffle(options)
            for left, mark, right in options:
                subject = left + mark + right
                if (len(left)+len(right)<8 or REVISED.search(subject) or NOISE.search(subject)
                        or PERSONAL.search(subject) or any(p in subject for p in PRIVATE)):
                    continue
                left, right = CONVERT.convert(left), CONVERT.convert(right)
                h = number("pair-edge/"+doc)
                n = min(len(right), 2+h%5)
                offset = min(len(right)-n, (h//10)%10) if (h//100)%3 else 0
                ctx = (left+mark+right[:offset])[-20:]
                gold = right[offset:offset+n]
                raw_han = ctx.replace(mark, "")+gold
                if len(raw_han)<7 or raw_han in texts or ctx+gold in seen or any(p in raw_han for p in PRIVATE):
                    continue
                key = "".join(pinyin(right)[offset:offset+n])
                if not re.fullmatch("[a-z]{1,63}", key):
                    continue
                found[source].append(dict(id=doc+"/boundary", context=ctx, keys=key, target=gold))
                excluded.add(doc)
                seen.add(ctx+gold)
                texts.add(raw_han)
                break
            if len(found[source]) >= 18000:
                break
        print("available", source, len(found[source]), flush=True)
    n = min(len(found["chat"]), len(found["web"]), 15000)
    if n < 5000:
        raise ValueError("Too few independent punctuation samples")
    batches = {"dev": [], "locked": []}
    for source, items in found.items():
        rng.shuffle(items)
        batches["dev"].extend(items[:n//3])
        batches["locked"].extend(items[n//3:n])
    facts = {}
    for name, items in batches.items():
        rng.shuffle(items)
        cache = pools(dict.fromkeys(r["keys"] for r in items))
        for r in items:
            r["choices"] = cache[r["keys"]]
        dst = dest/(name+".jsonl")
        dump(dst, items)
        facts[name] = dict(rows=len(items), sha=sha(dst), docs=len({r["id"] for r in items}))
        print(name, facts[name], flush=True)
    save(dest/"sealed.json", facts)


def forbidden(root, dev):
    texts, docs = held(root)
    for name, m in read(dev/"sealed.json").items():
        data = dev/(name+".jsonl")
        if sha(data) != m["sha"]:
            raise ValueError("Boundary validation changed")
        for sample in rows(data):
            docs.add(sample["id"].rsplit("/", 1)[0])
            text = sample["context"] + sample["target"]
            texts.add(text)
            texts.add("".join(re.findall(HAN, text)))
    # Two disjoint byte ranges keep the root of the automaton small.
    tree = ahocorasick.Automaton()
    table = {i:chr(256+(i>>8))+chr(i&255) for i in range(0x4e00,0xa000)}
    for text in texts:
        if len(text) >= 5 and re.fullmatch(HAN+"+", text):
            tree.add_word(text.translate(table), True)
    for name in PRIVATE:
        tree.add_word(name.translate(table), True)
    tree.make_automaton()
    return tree, table, docs


def public(source, seed):
    if source == "chat":
        if sha(SRC/"chat.gz") != CHAT:
            raise ValueError("Wrong dialogue file")
        for sid, raw in documents(source, 0, SOURCES[source][0]):
            # Separate messages are never joined. No imaginary dialogue context.
            yield "chat/"+sid, [s.replace(" ", "") for s in json.loads(raw)]
    else:
        if sha(SRC/"web.parquet") != SHA:
            raise ValueError("Wrong public documents")
        # Interleave contiguous ranges so a single crawl date cannot dominate a shard.
        groups = list(range(0, SOURCES[source][0], 30))
        random.Random(seed).shuffle(groups)
        for begin in groups:
            for sid, raw in documents("web", begin, min(SOURCES["web"][0], begin+30)):
                yield "web/"+sid, [raw[:2400]]


def stream(root, dev, dest, source, count):
    dest.mkdir(parents=True, exist_ok=True)
    tree, encoding, docs = forbidden(root, dev)
    ids, table = transforms()
    taken = bytearray((MASK+1)//8)
    seed = SEED+int(source == "web")
    rng = random.Random(seed)
    start = time.monotonic()
    buf = bytearray()
    shard = 0
    stats = Counter()
    for doc, parts in public(source, seed):
        if doc in docs:
            continue
        num = 0
        for raw in parts:
            if PERSONAL.search(raw):
                continue
            for left, mark, right in edges(raw):
                left = left.translate(table)
                right = right.translate(table)
                if len(left)+len(right) < 7 or REVISED.search(left+right):
                    continue
                # At most 20 context symbols and at most 32 next-token positions.
                left = left[-19:]
                right = right[:min(19, 30-len(left))]
                if len(left) > 8 and rng.random() < .16:
                    left = left[-rng.randint(3, 8):]
                if next(tree.iter((left+right).translate(encoding)), None) is not None:
                    continue
                a, b = left.translate(ids), right.translate(ids)
                if "\1" in a+b:
                    continue
                token = a+"\1"+b
                h = xxhash.xxh3_64_intdigest(token) & MASK
                pos, bit = h>>3, 1<<(h&7)
                if taken[pos] & bit:
                    continue
                taken[pos] |= bit
                seq = "\2"+token
                if len(seq)>32:
                    raise ValueError("Too many positions")
                buf.extend(seq.ljust(32, "\0").encode("utf-16-le"))
                stats["rows"] += 1
                stats["after"] += len(b)
                stats["before"] += len(a)
                stats["mark/"+mark] += 1
                num += 1
                if stats["rows"] == 524288:
                    shard += 1
                    name = f"edge-{source}-{shard:02}"
                    file = dest/(name+".u16.gz")
                    with file.open("xb") as raw_out, gzip.GzipFile("", "wb", 1, raw_out, mtime=0) as zipped:
                        zipped.write(buf)
                    meta = dict(sha=sha(file), source=source, until=doc, counts=stats, seed=seed,
                                vocab=sha(OUT/"vocab.json"), reserved=sha(dev/"sealed.json"))
                    save(dest/(name+".json"), meta)
                    print(name, stats["after"], stats["before"], round(time.monotonic()-start, 1), flush=True)
                    stats = Counter()
                    buf.clear()
                    if shard == count:
                        return
                if num >= (4 if source == "chat" else 16):
                    break
            if num >= (4 if source == "chat" else 16):
                break
    print("exhausted", source, shard, stats["rows"], flush=True)


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("root", type=Path)
    p.add_argument("dev", type=Path)
    p.add_argument("--source", choices=("chat", "web"))
    p.add_argument("--dest", type=Path)
    p.add_argument("--count", type=int, default=4)
    a = p.parse_args()
    if a.source:
        if not a.dest or a.count < 1:
            p.error("Training requires a destination and a positive count")
        stream(a.root, a.dev, a.dest, a.source, a.count)
    else:
        reserve(a.root, a.dev)
