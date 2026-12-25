"""Sample homophone competitions inside natural, training-only Han clauses.

This stage changes the 8M weights only. No labels are inferred from a model.
An alternative replaces a single dictionary span with a different reading of
the same full pinyin. Words before and after that span are kept verbatim.
"""
from __future__ import annotations
import argparse
from collections import Counter, defaultdict
from contextlib import ExitStack
import gzip
from pathlib import Path
import random
import struct
import time

import numpy as np
import xxhash

from .data import BASE, OUT, PRIVATE, ROOT, SCALE, pinyin, read, rows, save, sha
from .pack_rank import CTX, SIZE, SLOTS, START, WIDTH, record
from .short_train import blocked

SEED = 816701
FIRST = 14
ROWS = 460800
WORDS = BASE/"data-v2/words.bin"


class Seen:
    """One-sided membership test. A hash collision only drops a training sample."""
    def __init__(self, power=30):
        self.mask = (1 << power) - 1
        self.bits = bytearray(1 << (power-3))

    def add(self, context, word):
        h = xxhash.xxh3_64_intdigest(context[-(CTX-1):] + "|" + word) & self.mask
        i, mask = h >> 3, 1 << (h & 7)
        if self.bits[i] & mask:
            return False
        self.bits[i] |= mask
        return True


def exclude_previous(chars, seen):
    stamps = {}
    for i in range(1, 11):
        key = f"p{i:02}"
        data = SCALE/"parts"/(key+".tsv.gz")
        digest = sha(data)
        if digest != read(data.with_name(key+".json"))["sha256"]:
            raise ValueError("Candidate source changed")
        with gzip.open(data, "rt") as f:
            for line in f:
                _, ctx, _, gold, _ = line.split("\t", 4)
                seen.add(ctx, gold)
        stamps[key] = digest
        print("excluded", key, flush=True)
    for key in ("p11", "p12", "p13"):
        data = OUT/"rank"/(key+".npy.gz")
        digest = sha(data)
        if digest != read(OUT/"rank"/(key+".meta.json"))["sha_gz"]:
            raise ValueError("Sentence source changed")
        with gzip.open(data, "rb") as f:
            a = np.frombuffer(f.read(), "<i2").reshape(-1, SIZE)
        if np.any(a[:, 2] != 1):
            raise ValueError("Unexpected left context")
        labels, idx = a[:, 0], np.arange(len(a))
        length = a[idx, 4+labels]
        gold = a[:, START+CTX:].reshape(-1, SLOTS, WIDTH)[idx, labels]
        for x, n in zip(gold, length, strict=True):
            seen.add("", "".join(chars[i] for i in x[:n]))
        stamps[key] = digest
        print("excluded", key, flush=True)
    return stamps


def alternatives(words, ids):
    data = words.read_bytes()
    magic, n = struct.unpack_from("<4sI", data)
    if magic != b"QPY1" or len(data) < 8+n*4:
        raise ValueError("Invalid dictionary")
    candidates = defaultdict(list)
    for (o,) in struct.iter_unpack("<I", data[8:8+n*4]):
        a, b, cost, mask = struct.unpack_from("<BBHQ", data, o)
        if b not in (3, 6, 9) or mask.bit_count() != b//3-1:
            continue
        k = data[o+12:o+12+a]
        if not k.isalpha():
            continue
        word = data[o+12+a:o+12+a+b].decode()
        if len(word)*3 != b or any(c not in ids for c in word) or any(p in word for p in PRIVATE):
            continue
        candidates[k.decode(), mask].append((cost, word))
    result = {}
    for (key, _), group in candidates.items():
        if len(group) < 2:
            continue
        # Exclude uncommon alternate pronunciations on the target side.
        texts = tuple(w for _, w in sorted(group)[:16])
        for word in texts:
            if "".join(pinyin(word)) == key:
                result[word] = texts
    return result


def compete(text, lex, rng):
    """Choose the contrast *before* deciding how many surrounding characters to type."""
    # Prefer whole ambiguous compounds when one exists. Otherwise compare characters.
    offset = rng.randrange(len(text))
    word = None
    if rng.random() < .74:
        for j in range(len(text)):
            i = (offset+j) % len(text)
            for n in (3, 2):
                if i+n <= len(text) and text[i:i+n] in lex:
                    word = text[i:i+n]
                    break
            if word:
                break
    if word is None:
        i = offset
        word = text[i]
        if word not in lex:
            return None
    j = i+len(word)
    # Include both whole phrases and context-dependent differences. Do not
    # presume that every actual input stops exactly at a dictionary boundary.
    mode = rng.random()
    if mode < .28 and i and len(word) >= 2:
        start, end = i, j
    else:
        end = min(len(text), j+rng.choice((0, 0, 1, 1, 2, 3)))
        start = max(0, end-rng.randint(max(3, end-i), 10))
        if end-start < 3:
            end = min(len(text), start+3)
    if start == 0 and end < 3:
        return None
    pool = lex[word]
    rivals = [w for w in pool if w != word]
    if len(rivals) >= SLOTS:
        rivals = rivals[:4] + rng.sample(rivals[4:], SLOTS-5)
    options = [text[start:i]+w+text[j:end] for w in [word]+rivals]
    if any(p in w for w in options for p in PRIVATE):
        return None
    rng.shuffle(options)
    return text[:start], text[start:end], options, len(word), end-j


def streams():
    for folder in (OUT/"train", OUT/"extra/train"):
        for meta in sorted(folder.glob("*.json")):
            stamp = read(meta)
            kind = stamp["source"]
            quota = {"chat": 24000, "talk": 24800, "web": 3600, "more": 3600}[kind]
            if meta.stem == "chat07":
                quota = 12000
            elif meta.stem == "talk04":
                quota = 0  # The final fragment contains only 53k shorter records.
            if quota:
                yield meta.with_suffix(".u16.gz"), stamp, quota


def exclusions(holdout):
    # General data may share a spelling with training. Only strict spellings and
    # regression spellings are reserved as keys, regardless of context.
    texts, _ = blocked()
    banned = set()
    for key in ("strict", "strict-dev"):
        banned.update(r["keys"] for r in rows(OUT/(key+".jsonl")))
    for key in ("pairs", "compounds", "join-dev"):
        for r in rows(OUT/(key+".jsonl")):
            texts.add(r["context"] + r["target"])
    for line in (ROOT/"Tests/RankingCases.tsv").read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        _, ctx, key, word = line.split("\t")
        banned.add(key)
        texts.add(("" if ctx == "-" else ctx)+word)
    locked = read(holdout/"sealed.json")["sha"]
    for key, digest in locked.items():
        path = holdout/(key+".jsonl")
        if sha(path) != digest:
            raise ValueError("Fresh lockbox changed")
        texts.update(r["context"] + r["target"] for r in rows(path))
    return texts, banned, locked


def mine(dest, holdout, count):
    if not 1 <= count <= 10:
        raise ValueError("Unsupported shard count")
    dest.mkdir(parents=True, exist_ok=False)
    if sha(WORDS) != read(SCALE/"bench/manifest.json")["dictionary"]:
        raise ValueError("Dictionary changed")
    chars = read(OUT/"vocab.json")["tokens"]
    ids = {c:i for i, c in enumerate(chars)}
    vocab = sha(OUT/"vocab.json")
    lex = alternatives(WORDS, ids)
    print("spans", Counter(map(len, lex)), flush=True)
    seen = Seen()
    prior = exclude_previous(chars, seen)
    texts, banned, locked = exclusions(holdout)
    table = dict(enumerate(chars))
    rng = random.Random(SEED)
    sources = {}
    names = [f"p{i:02}" for i in range(FIRST, FIRST+count)]
    stats = [Counter() for _ in names]
    started = time.monotonic()
    if sum(q for _, _, q in streams()) != ROWS:
        raise ValueError("Stream quota mismatch")
    with ExitStack() as stack:
        out = []
        for name in names:
            raw = stack.enter_context((dest/(name+".partial")).open("xb"))
            out.append(stack.enter_context(gzip.GzipFile("", "wb", 1, raw, mtime=0)))
        for path, meta, quota in streams():
            if sha(path) != meta["sha"] or vocab != meta["vocab"]:
                raise ValueError("Invalid training clause source")
            sources[path.name] = meta["sha"]
            with gzip.open(path, "rb") as f:
                clauses = f.read().decode("utf-16-le").split("\3")
            # Sample from throughout the file, including its later documents.
            indices = np.random.default_rng(SEED+len(sources)).permutation(len(clauses))
            kept = 0
            batch = [[] for _ in names]
            for idx in indices:
                part = clauses[idx]
                if len(part) < 5:
                    continue
                text = part[1:].translate(table)
                if any(p in text for p in PRIVATE):
                    continue
                sample = compete(text, lex, rng)
                if not sample:
                    continue
                context, gold, options, width, after = sample
                if (context+gold in texts or context[-20:]+gold in texts or
                        not seen.add(context, gold) or "".join(pinyin(gold)) in banned):
                    continue
                row = record(context, options, options.index(gold), ids)
                slot = kept % count
                batch[slot].append(row)
                m = stats[slot]
                m[meta["source"]] += 1
                m[f"span-{width}"] += 1
                m["suffix" if after == 0 else "inside"] += 1
                m["ctx" if context else "full"] += 1
                if len(batch[slot]) == 2048:
                    out[slot].write(np.asarray(batch[slot], dtype="<i2").tobytes())
                    batch[slot].clear()
                kept += 1
                if kept == quota*count:
                    break
            if kept != quota*count:
                raise ValueError(f"Insufficient data in {path.name}: {kept}")
            for dst, records in zip(out, batch, strict=True):
                if records:
                    dst.write(np.asarray(records, dtype="<i2").tobytes())
            del clauses, indices
            print(path.name, kept, round(time.monotonic()-started, 1), flush=True)
    for name, m in zip(names, stats, strict=True):
        file = dest/(name+".npy.gz")
        (dest/(name+".partial")).rename(file)
        if m["full"] + m["ctx"] != ROWS:
            raise ValueError("Incomplete shard")
        save(dest/(name+".meta.json"), dict(sha_gz=sha(file), rows=ROWS, vocab=vocab,
             seed=SEED, counts=m, shards=sources, prior=prior, locked=locked, dictionary=sha(WORDS)))
        print(name, m, file.stat().st_size, sha(file), flush=True)


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("dest", type=Path)
    p.add_argument("holdout", type=Path)
    p.add_argument("--count", type=int, default=6)
    a = p.parse_args()
    mine(a.dest, a.holdout, a.count)
