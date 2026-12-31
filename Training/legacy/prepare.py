"""Prepare candidate pools on Mac, with no installed dictionaries or personal data."""
import argparse
import bz2
import collections
import csv
import hashlib
import json
from pathlib import Path
import re
import subprocess

from opencc import OpenCC
from pypinyin import lazy_pinyin

SOURCE = "7e80ae8132ad6891a9c4e5effeee88003d28597da9902618827200a499433d4b"
CONVERT = OpenCC("t2s")
ROOT = Path(__file__).resolve().parents[2]


def sha(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()


def number(s):
    return int.from_bytes(hashlib.sha256(s.encode()).digest()[:8], "little")


def excluded(extra):
    texts, keys = set(), set()
    for name in ["MobileBench/cases.tsv", "MobileBench/suite/dev.tsv",
                 "MobileBench/suite/holdout.tsv", *extra]:
        with (ROOT/name).open(encoding="utf-8-sig") as source:
            for t in csv.DictReader(source, delimiter="\t"):
                texts.update([t["target"], t.get("context", "") + t["target"]])
                keys.update([t["keys"], t.get("clean")])
    for name in ["Tests/RankingCases.tsv","Experiments/MiniIME/check.tsv","Experiments/MiniIME/cases.tsv"]:
        path = ROOT/name
        if not path.exists():
            continue
        for line in path.read_text().splitlines():
            if line and not line.startswith("#"):
                _, context, key, value = line.split("\t")
                texts.update([value, context+value])
                keys.add(key)
    return texts, keys


def samples(source, extra):
    texts, keys = excluded(extra)
    seen = set()
    with bz2.open(source, "rt", encoding="utf-8") as f:
        for line in f:
            sid, lang, raw, author, *_ = line.rstrip("\n").split("\t")
            if lang != "cmn" or not sid.isdecimal():
                continue
            # One example per normalized source sentence. Group punctuation
            # variants and traditional/simplified duplicates before splitting.
            text = CONVERT.convert(raw.strip(" 。！？!?…“”"))
            if not re.fullmatch("[一-鿿]{4,20}", text) or text in texts or text in seen:
                continue
            seen.add(text)
            v = number("span/" + text)
            n = len(text) if v%3 == 0 and len(text)<=12 else min(len(text)-1, 2+(v//3)%5)
            ctx, target = text[:-n], text[-n:]
            py = lazy_pinyin(text)
            if len(py)!=len(text):
                continue
            key = "".join(py[-n:])
            if target in texts or key in keys or "".join(py) in keys or not re.fullmatch("[a-z]{2,63}", key):
                continue
            # Same ambiguous spelling always goes to the same fold.
            bucket = number("keys/" + key)%100
            split = "test" if bucket<5 else "valid" if bucket<10 else "train"
            yield split, sid, author, ctx, key, target


def main():
    p = argparse.ArgumentParser()
    p.add_argument("source", type=Path)
    p.add_argument("out", type=Path)
    p.add_argument("--exclude", action="append", default=[])
    args = p.parse_args()
    if sha(args.source) != SOURCE:
        raise ValueError("Unexpected Tatoeba snapshot, review before changing the hash")
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=False)
    subprocess.run(["python3", "Tools/lexicon.py", out/"words.bin"], check=True, cwd=ROOT)
    subprocess.run(["clang", "-O2", "-fobjc-arc", "-ISources", "-framework", "Foundation",
                    "Sources/Candidate.m", "Sources/Engine.m", "Sources/English.m", "Training/legacy/pool.m", "-o", out/"pool"],
                   check=True, cwd=ROOT)
    rows = list(samples(args.source, args.exclude))
    spellings = sorted({r[4] for r in rows})
    print("Sentences", len(rows), "unique spellings", len(spellings), flush=True)
    proc = subprocess.run([out/"pool", out/"words.bin"], text=True, check=True,
                          input="".join(k+"\n" for k in spellings), stdout=subprocess.PIPE)
    pools = {}
    for key, line in zip(spellings, proc.stdout.splitlines(), strict=True):
        got, *pool = line.split("\t")
        if got!=key:
            raise ValueError("Misaligned probe result")
        pools[key] = [w for w in pool if w and re.fullmatch("[一-鿿]{1,24}", w)]
    counts = {}
    freq = collections.Counter()
    with (out/"credits.tsv").open("w") as credits:
        for split in ("train","valid","test"):
            c = counts[split] = collections.Counter()
            with (out/f"{split}.jsonl").open("w") as f:
                for fold, sid, author, ctx, key, target in rows:
                    if fold!=split:
                        continue
                    pool = pools[key]
                    c["total"] += 1
                    c["recalled"] += int(target in pool)
                    c["ambiguous_recalled"] += int(target in pool and len(pool)>1)
                    if split=="train":
                        if target not in pool or len(pool)<2:
                            continue
                        freq.update(ctx+"".join(pool))
                    # No injecting the gold answer into the model's choices.
                    print(sid, author, sep="\t", file=credits)
                    print(json.dumps(dict(id=sid, context=ctx, keys=key, choices=pool, target=target),
                                     ensure_ascii=False), file=f)
    tokens = ["<pad>", "<unk>", "<sep>"] + [w for w,_ in freq.most_common(8189)]
    (out/"tokens.json").write_text(json.dumps(tokens,ensure_ascii=False))
    info = dict(source=SOURCE, dictionary=sha(out/"words.bin"), counts=counts, tokens=len(tokens),
                excluded=[str(n) for n in args.exclude], files={p.name:sha(p) for p in out.iterdir()
                    if p.suffix in (".jsonl",".json",".tsv")})
    print(json.dumps(info["counts"]))
    (out/"manifest.json").write_text(json.dumps(info, indent=2)+"\n")


if __name__=="__main__":
    main()
