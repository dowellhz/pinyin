"""Compare offline candidate text only. No inference about keystrokes or commits."""
from collections import defaultdict
from pathlib import Path
import argparse
import csv
import json
import unicodedata


def load_tasks(path):
    with Path(path).open(encoding="utf-8-sig") as f:
        rows = list(csv.DictReader(f, delimiter="\t"))
    if not rows or len({t["id"] for t in rows}) != len(rows) or any(
            not t["target"] or not t["id"] or not t["keys"] or not t["group"] for t in rows):
        raise ValueError("Missing or duplicate task")
    return rows


def read_outputs(files):
    result = {}
    for path in files:
        with Path(path).open(encoding="utf-8") as f:
            for line in f:
                item = json.loads(line)
                key = item["id"]
                if key in result:
                    raise ValueError(f"Duplicate output {key}")
                if "texts" in item:
                    texts = item["texts"]
                else:
                    texts = [c["text"] for c in item["candidates"]]
                if not isinstance(texts, list) or any(not isinstance(x, str) or not x for x in texts):
                    raise ValueError(f"Invalid output {key}")
                result[key] = texts[:8]
    return result


def rank(target, items):
    goal = unicodedata.normalize("NFC", target)
    return next((i for i, text in enumerate(items[:8], 1)
                 if unicodedata.normalize("NFC", text) == goal), 0)


def counts(ranks):
    return {"n": len(ranks), "top1": ranks.count(1), "top3": sum(0 < i <= 3 for i in ranks),
            "top8": len(ranks) - ranks.count(0), "second": ranks.count(2)}


def compare(tasks, outputs):
    if not tasks or len(set(t["id"] for t in tasks)) != len(tasks):
        raise ValueError("Empty or duplicate tasks")
    groups = defaultdict(list)
    for i, task in enumerate(tasks):
        if task.get("context"):
            raise ValueError("No context allowed in standalone comparison")
        groups[task["group"]].append(i)
    metrics = {}
    for name, output in outputs.items():
        if set(output) != {t["id"] for t in tasks}:
            raise ValueError(f"Different test coverage for {name}")
        ranks = [rank(t["target"], output[t["id"]]) for t in tasks]
        parts = {k: counts([ranks[i] for i in ix]) for k, ix in groups.items()}
        metrics[name] = dict(counts(ranks), groups=parts,
                             macro_top1=sum(p["top1"]/p["n"] for p in parts.values())/len(parts),
                             empty=sum(not v for v in output.values()),
                             less_than_8=sum(len(v)<8 for v in output.values()))
    return metrics


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tasks", type=Path)
    parser.add_argument("engines", nargs="+", metavar="NAME=JSONL")
    args = parser.parse_args()
    tests = [t for t in load_tasks(args.tasks) if not t.get("context")]
    engines = {}
    for spec in args.engines:
        name, path = spec.split("=", 1)
        if not name or name in engines:
            parser.error("Empty or duplicate engine name")
        engines[name] = read_outputs([path])
    print(json.dumps(compare(tests, engines), ensure_ascii=False, indent=2))
