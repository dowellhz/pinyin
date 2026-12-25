"""Write a key-only decoder query file, or encode returned alternatives for LM training."""
import argparse
from collections import Counter
import gzip
import json
import os
from pathlib import Path
from itertools import zip_longest

import numpy as np
from build_variants import Exclusions, digest


def query_order(rows):
    return list(dict.fromkeys(r[k] for r in rows for k in ("keys", "clean")))


def pack(rows, candidates, ids, guard):
    # Guarantee that identical spellings are treated identically by the decoder.
    # Supervised training puts the observed target in slot 0, never used at inference.
    data = np.zeros((len(rows), 6, 8), dtype="<u2")
    counts = Counter()
    for i, row in enumerate(rows):
        target = row["target"]
        if (not guard.safe_target(target) or not guard.safe_code(row["keys"])
                or not guard.safe_code(row["clean"]) or not 3 <= len(target) <= 8):
            raise ValueError("Unexpected training input")
        original = candidates[row["keys"]]
        full = candidates[row["clean"]]
        if target in original:
            counts["available_from_keys"] += 1
        if target in full:
            counts["available_from_full"] += 1
        words = [target]
        for pair in zip_longest(original, full):
            for text in pair:
                if (text and len(text) == len(target) and text not in words and
                        all(c in ids for c in text) and guard.safe_target(text)):
                    words.append(text)
        for j, text in enumerate(words[:6]):
            data[i, j, :len(text)] = [ids[c] for c in text]
        counts["with_alternatives"] += len(words) > 1
        counts[row["category"]] += 1
    return data, dict(counts)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--input", required=True, type=Path)
    p.add_argument("--vocab", type=Path, default=Path("Resources/Smart/vocab.json"))
    p.add_argument("--pool", type=Path)
    p.add_argument("--exclude", nargs="+", type=Path)
    p.add_argument("--out", required=True, type=Path)
    args = p.parse_args()
    os.umask(0o077)
    if args.out.exists():
        raise FileExistsError(args.out)
    meta = json.loads((args.input / "manifest.json").read_text())
    path = args.input / "variants.jsonl.gz"
    if digest(path) != meta["output"] or not meta["synthetic"]:
        raise ValueError("Unexpected source")
    with gzip.open(path, "rt", encoding="utf-8") as f:
        rows = [json.loads(line) for line in f]
    keys = query_order(rows)
    if not args.pool:
        args.out.write_text("".join(k + "\n" for k in keys))
        return
    if not args.exclude:
        p.error("Supply the same held-out files as build_variants.py, plus any later evaluation sets")
    guard = Exclusions(args.exclude)
    lookup = {}
    with args.pool.open(encoding="utf-8") as stream:
        for expected, line in zip(keys, stream, strict=True):
            key, status, *words = line.rstrip("\n").split("\t")
            if key != expected or status not in ("0", "1", "2") or len(words) > 10:
                raise ValueError("Mismatched decoder response")
            lookup[key] = words
    vocab = json.loads(args.vocab.read_text())["tokens"]
    data, report = pack(rows, lookup, {w: i for i, w in enumerate(vocab)}, guard)
    with args.out.open("xb") as f:
        np.savez_compressed(f, alternatives=data, source=meta["output"], vocabulary=digest(args.vocab))
    print(json.dumps(dict(counts=report, queries=len(keys), output=digest(args.out), pool=digest(args.pool),
                          guard=guard.identity, source=meta["output"]), indent=2))


if __name__ == "__main__":
    main()
