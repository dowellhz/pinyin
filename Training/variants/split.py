"""Construct development/holdout controls after the training sample is sealed."""
import argparse
import csv
import gzip
import json
import os
from pathlib import Path
import tempfile

from build_variants import CHAT_SHA, Exclusions, digest, generate, audit


def exclude(guard, row):
    guard.docs.add(int(row["unit"].split("/")[1]))
    guard.targets.add(row["target"])
    guard.codes.update([row["keys"], row["clean"]])


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--chat", required=True, type=Path)
    p.add_argument("--input", required=True, type=Path)
    p.add_argument("--exclude", required=True, nargs="+", type=Path)
    p.add_argument("--out", required=True, type=Path)
    args = p.parse_args()
    os.umask(0o077)
    if args.out.exists():
        raise FileExistsError(args.out)
    guard = Exclusions(args.exclude)
    manifest = json.loads((args.input / "manifest.json").read_text())
    train = args.input / "variants.jsonl.gz"
    if (digest(train) != manifest["output"] or guard.identity != manifest["guard_digest"]
            or digest(args.chat) != CHAT_SHA):
        raise ValueError("Supply the exact source, training archive and exclusion set")
    with gzip.open(train, "rt", encoding="utf-8") as f:
        for line in f:
            exclude(guard, json.loads(line))
    guard.docs.update(range(305_000))
    args.out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.out.parent) as tmp:
        stage = Path(tmp) / "data"
        stage.mkdir()
        report = {}
        for name, seed, count in [("dev", 1937328, 720), ("hold", 2665103, 1800)]:
            rows = list(generate(args.chat, guard, count, seed, 900_000))
            raw = stage / (name + ".jsonl")
            with raw.open("x", encoding="utf-8") as out:
                for row in rows:
                    print(json.dumps(row, ensure_ascii=False, separators=(",", ":")), file=out)
            check = Path(tmp) / (name + ".gz")
            with gzip.open(check, "wb") as f:
                f.write(raw.read_bytes())
            audit(check, guard, count, 900_000)
            tsv = stage / (name + ".tsv")
            with tsv.open("x", newline="", encoding="utf-8") as out:
                writer = csv.writer(out, delimiter="\t", lineterminator="\n")
                writer.writerow(["group", "keys", "target"])
                for r in rows:
                    writer.writerow([r["category"], r["keys"], r["target"]])
                for r in rows:
                    writer.writerow(["clean", r["clean"], r["target"]])
            report[name] = dict(seed=seed, n=len(rows), sha256=digest(raw), table=digest(tsv))
            for row in rows:
                exclude(guard, row)
        (stage / "split.json").write_text(json.dumps(report, indent=2) + "\n")
        stage.rename(args.out)


if __name__ == "__main__":
    main()
