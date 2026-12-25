"""Evaluate the frozen variant experiment locally against the same Mac dictionary."""
import argparse
from collections import Counter, defaultdict
import csv
import json
import os
from pathlib import Path
import subprocess
import tempfile

from beam import search
from build_variants import Exclusions, digest
from channel import read_channel
from combine import ordered
from decode import fetch_pool, lm_scores, proposals
from propose import propose
from protect import select
import re
import torch

ROOT = Path(__file__).resolve().parents[2]


def read_cases(path, guard):
    with path.open(encoding="utf-8-sig") as f:
        for row in csv.DictReader(f, delimiter="\t"):
            k, text, group = row["keys"], row["target"], row["group"]
            if not guard.safe_target(text) or not guard.safe_code(k):
                raise ValueError("Reserved example in input")
            if (not re.fullmatch("[a-z]{1,63}", k) or not text or not group or
                    group[0] in "=+-@＝＋－＠" or group != group.strip()):
                raise ValueError("Invalid benchmark row")
            yield group, k, text


def query(probe, contents, keys, tmp):
    results = {}
    for start in range(0, len(keys), 2048):
        block = keys[start:start+2048]
        requests = tmp / "requests.tsv"
        requests.write_text("".join(f"x{i}\tq\t\t{k}\t-\n" for i, k in enumerate(block)))
        proc = subprocess.run([probe, contents, requests, "settled", "0"], check=True,
                              stdout=subprocess.PIPE, text=True, timeout=900)
        for i, (key, line) in enumerate(zip(block, proc.stdout.splitlines(), strict=True)):
            row = json.loads(line)
            if row["id"] != f"x{i}" or row["measurement"] != "settled":
                raise ValueError("Unexpected engine result")
            results[key] = [(v["text"], v["consumed"] == len(key)) for v in row["candidates"]]
    return results


def predict(keys, current, store, weights, vocab, channel, guard):
    torch.set_num_threads(3)
    channel_net = read_channel(channel)
    predictions = dict(zip(keys, propose(channel_net, keys), strict=True))
    extras = {k: [job for job in proposals(k, p) if guard.safe_code(job[0])]
              for k, p in predictions.items()}
    extra_keys = sorted({job[0] for jobs in extras.values() for job in jobs})
    abbr_keys = [k for k, p in predictions.items() if sum(p["modes"][1:3]) > .35]
    literal = store(extra_keys, True)
    expanded = store(abbr_keys, False)
    records = {}
    words = set()
    for k in keys:
        def keep(w):
            return guard.safe_target(w) and re.fullmatch("[一-鿿]{1,16}", w)

        direct = [w for w, full in current[k] if full and keep(w)]
        direct += [w for w in expanded.get(k, ()) if keep(w) and w not in direct]
        others = [(a, b, p, j, literal[a]) for a, b, p, j in extras[k] if literal[a]]
        records[k] = dict(key=k, base=current[k], probs=predictions[k]["modes"],
                          direct=direct, others=others)
        words.update(direct)
        words.update(w for *_, pool in others for w in pool)
    scores = lm_scores(words, weights, vocab)
    modes = {k: x["probs"] for k, x in records.items() if 3 <= len(k) <= 35 and sum(x["probs"][1:3]) >= .65}
    beam = search(sorted(modes), modes, channel, weights, vocab, width=12) if modes else {}
    repaired, complete, stable = {}, {}, {}
    for k, record in records.items():
        record["lm"] = scores
        repaired[k] = ordered(record)
        record["beam"] = [row for row in beam.get(k, ()) if guard.safe_target(row[0])]
        complete[k] = ordered(record)
        stable[k] = select(record)
    return repaired, complete, stable


def measure(data, raw, lm, repaired, complete, stable):
    counts = defaultdict(Counter)
    for group, k, target in data:
        g = counts[group]
        g["n"] += 1
        for name, result in (("original", raw), ("lm", lm), ("channel", repaired), ("beam", complete),
                             ("protected", stable)):
            output = [text for text, full in result[k]]
            for limit in (1, 3, 8):
                g[f"{name}_{limit}"] += target in output[:limit]
        old = bool(raw[k]) and raw[k][0][0] == target
        new = bool(stable[k]) and stable[k][0][0] == target
        g["wins"] += new and not old
        g["losses"] += old and not new
    return counts


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("cases", type=Path, help="group, keys, target TSV with header")
    p.add_argument("--app", type=Path, default=Path.home() / "Library/Input Methods/QingPin.app")
    p.add_argument("--bench", type=Path, default=ROOT / "build/轻拼准确率.app")
    p.add_argument("--pool", type=Path, default=ROOT / "build/variant-pool")
    p.add_argument("--model", type=Path, default=ROOT / "build/ime-lab/variant-model")
    p.add_argument("--out", type=Path, required=True)
    a = p.parse_args()
    os.umask(0o077)
    if a.out.exists():
        raise FileExistsError(a.out)
    guard = Exclusions([])
    rows = list(read_cases(a.cases, guard))
    keys = sorted({k for _, k, _ in rows})
    if not keys or len(rows) > 100000:
        p.error("Expected 1–100000 cases")
    contents = a.app.resolve() / "Contents"
    resources = contents / "Resources"
    dictionary = resources / "words.bin"
    probe = a.bench / "Contents/Helpers/QingPinProbe"
    weights = a.model / "rank1/rank-2.safetensors"
    channel = a.model / "channel1/channel-16.safetensors"
    native = (a.model / "native-2").resolve()
    vocab = native / "vocab.json"
    meta = json.loads((native / "model.json").read_text())
    if meta["source"] != digest(weights) or meta["graph"] != digest(native / "lm.qpc"):
        raise ValueError("Native and training weights disagree")
    with tempfile.TemporaryDirectory() as folder:
        tmp = Path(folder)
        proxy = tmp / "Resources"
        proxy.mkdir()
        for filename in ("words.bin", "short.qps", "pairs.qpl", "name-scores.json"):
            (proxy / filename).symlink_to(resources / filename)
        (proxy / "Smart").symlink_to(native, target_is_directory=True)
        raw = query(probe, contents, keys, tmp)
        current = query(probe, tmp, keys, tmp)

        def store(queries, literal):
            items = fetch_pool(a.pool, dictionary, queries, literal)
            return {k: [w for w in r[1] if guard.safe_target(w)] for k, r in items.items()}

        repaired, complete, stable = predict(keys, current, store, weights, vocab, channel, guard)
        result = measure(rows, raw, current, repaired, complete, stable)
    summary = dict(n=len(rows), distinct=len(keys), metrics=result, cases=digest(a.cases),
                   lexicon=digest(dictionary), probe=digest(probe), pool=digest(a.pool),
                   trained_lm=digest(weights), channel=digest(channel))
    with a.out.open("x", encoding="utf-8") as f:
        json.dump(summary, f, ensure_ascii=False, indent=2)
        f.write("\n")
    for label, counts in result.items():
        print(label, counts["n"], " ".join(f'{100*counts[s+"_1"]/counts["n"]:.2f}%'
              for s in ("original", "lm", "channel", "beam", "protected")))


if __name__ == "__main__":
    main()
