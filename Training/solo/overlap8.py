"""Post-training overlap audit, independent of any model predictions.

Check raw training substrings, labeled context + target matches and document
identifiers in the two new holdouts. Also report overlaps after dropping
punctuation. Short strings below five Han characters are excluded only from
the substring statistic. This does not claim the reference models never saw
these documents or that no shorter training fragment can occur in a test.
"""
from __future__ import annotations

import argparse
from collections import Counter, defaultdict
import gzip
from pathlib import Path
import re

import ahocorasick
import numpy as np

from .data import OUT, SCALE, read, rows, save, sha
from .pack_rank import START, CTX, SIZE, SLOTS, WIDTH


def documents(path):
    data = list(rows(path))
    return [r["id"].rsplit("/", 1)[0] for r in data], [r["context"] + r["target"] for r in data]


def inspect(held, boundaries, edges, dest):
    if dest.exists():
        raise FileExistsError(dest)
    unigrams = read(OUT/"vocab.json")["tokens"]
    ids = {s:chr(i) for i, s in enumerate(unigrams)}
    vocab = sha(OUT/"vocab.json")
    samples = {"fresh": (held/"fresh.jsonl", read(held/"sealed.json")["sha"]["fresh"])}
    samples.update({k: (boundaries/(k+".jsonl"), meta["sha"])
                    for k, meta in read(boundaries/"sealed.json").items()})
    doc_seen = set()
    signatures = {}
    doc_labels = {}
    search = defaultdict(set)
    exact = defaultdict(set)
    flags = defaultdict(set)
    sizes = {}
    for name, (file, digest) in samples.items():
        if sha(file) != digest:
            raise ValueError("Changed holdout")
        docs, texts = documents(file)
        if len(set(docs)) != len(docs) or doc_seen.intersection(docs):
            raise ValueError("Holdouts share documents")
        doc_seen.update(docs)
        sizes[name] = len(texts)
        signatures[name] = digest
        for i, (doc, text) in enumerate(zip(docs, texts, strict=True)):
            entry = (name, i)
            doc_labels[doc] = entry
            continuous = re.sub(r"[^一-鿿]", "", text)
            exact[text].add(entry)
            exact[continuous].add(entry)
            for kind, sequence in (("raw", text), ("joined", continuous)):
                if len(continuous) < 5:
                    flags[entry].add("short")
                    continue
                tokens = "".join(ids.get(c, "\1") for c in sequence)
                if kind == "joined" and "\1" in tokens:
                    flags[entry].add("unknown")
                    continue
                search[tokens].add((entry, kind))
    matcher = ahocorasick.Automaton()
    for pattern, targets in search.items():
        matcher.add_word(pattern, targets)
    matcher.make_automaton()

    def scan(path, digest, label):
        if sha(path) != digest:
            raise ValueError("Bad shard hash")
        signatures[path.name] = digest
        with gzip.open(path, "rb") as f:
            encoded = f.read().decode("utf-16-le")
        for _, hits in matcher.iter(encoded):
            for entry, kind in hits:
                flags[entry].add(label + "_" + kind)

    raw = 0
    for folder in (OUT/"train", OUT/"extra/train"):
        for meta in sorted(folder.glob("*.json")):
            info = read(meta)
            if info["vocab"] != vocab:
                raise ValueError("Incompatible vocabulary")
            scan(meta.with_suffix(".u16.gz"), info["sha"], "pretrain")
            raw += 1
            if raw % 10 == 0:
                print("pretrain", raw, flush=True)
    if raw != 75:
        raise ValueError("Missing pretraining data")
    edge_count = 0
    for path in sorted(edges.glob("edge-*.u16.gz")):
        meta = read(path.with_name(path.name.removesuffix(".u16.gz")+".json"))
        if meta["vocab"] != vocab or meta["reserved"] != sha(boundaries/"sealed.json"):
            raise ValueError("Missing training exclusions")
        scan(path, meta["sha"], "boundary")
        edge_count += 1
    if edge_count != 8:
        raise ValueError("Missing boundary shards")
    for i in range(1, 11):
        base = SCALE/"parts"/f"p{i:02}"
        source = base.with_suffix(".tsv.gz")
        digest = read(base.with_suffix(".json"))["sha256"]
        if sha(source) != digest:
            raise ValueError("Ranking data changed")
        signatures[source.name] = digest
        with gzip.open(source, "rt") as f:
            for line in f:
                uid, ctx, _, gold, _ = line.split("\t", 4)
                if not uid.startswith(("web/", "chat/")):
                    continue
                doc = uid.rsplit("/", 1)[0]
                if doc in doc_labels:
                    flags[doc_labels[doc]].add("rank_document")
                for entry in exact.get(ctx+gold, ()):
                    flags[entry].add("rank_text")
        print("rank", i, flush=True)
    for i in range(11, 14):
        base = OUT/"rank"/f"p{i:02}"
        source = base.with_suffix(".npy.gz")
        digest = read(base.with_suffix(".meta.json"))["sha_gz"]
        if sha(source) != digest:
            raise ValueError("Sentence data changed")
        signatures[source.name] = digest
        with gzip.open(source, "rb") as f:
            table = np.frombuffer(f.read(), "<i2").reshape(-1, SIZE)
        if np.any(table[:, 2] != 1):
            raise ValueError("Expected whole-sentence records")
        idx, gold = np.arange(len(table)), table[:, 0]
        text = table[:, START+CTX:].reshape(-1, SLOTS, WIDTH)[idx, gold]
        for a, n in zip(text, table[idx, 4+gold], strict=True):
            for entry in exact.get("".join(unigrams[j] for j in a[:n]), ()):
                flags[entry].add("rank_sentence")
    summary = {}
    for name, n in sizes.items():
        counts = Counter()
        remove = []
        for i in range(n):
            checks = flags[name, i]
            counts.update(checks)
            if checks:
                remove.append(i)
        summary[name] = dict(total=n, matched=counts, drop=remove, clean=n-len(remove))
        print(name, n, counts, "clean", n-len(remove), flush=True)
    save(dest, dict(files=signatures, summary=summary, code=sha(Path(__file__))))


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("held", type=Path)
    p.add_argument("boundaries", type=Path)
    p.add_argument("edges", type=Path)
    p.add_argument("output", type=Path)
    a = p.parse_args()
    inspect(a.held, a.boundaries, a.edges, a.output)
