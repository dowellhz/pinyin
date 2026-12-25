"""Prepare local-only accuracy probes from two pinned, external benchmark files."""
import argparse
import ast
from collections import Counter
import csv
import hashlib
import io
import json
import os
from pathlib import Path
import re
import tempfile

import pypinyin
from build_variants import (Exclusions, NOISE, digest, may_be_abbreviated, phonetic, spell)

POOL_SHA = "35990c99d6365f22c87b002e8c5405472e4763fa5fdc0886265fff9733266079"
COLUMNS = ("org_index", "org_sentences", "org_sentences_pinyin", "pesedo_pinyin",
           "pesedo_details", "noise_num", "pseudo_type")
# Only the seven source fields. The file also contains unrelated model outputs.
FIELDS_SHA = "b59725e9bfb486db19a2e7e417981c92627a5a05b5bdb0f01e84152008b25f0e"
KIND = {"missing": "漏键", "extra": "多键", "typo": "替换"}


def load_source(path):
    with path.open("r", encoding="utf-8-sig", newline="") as f:
        rows = [{k: row[k] for k in COLUMNS} for row in csv.DictReader(f)]
    raw = io.StringIO()
    writer = csv.DictWriter(raw, fieldnames=COLUMNS, quoting=csv.QUOTE_ALL, lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)
    if hashlib.sha256(raw.getvalue().encode()).hexdigest() != FIELDS_SHA:
        raise ValueError("Unexpected Chinese Error Dataset revision")
    return [row for row in rows if row["pseudo_type"]]


def one_letter(a, b, kind):
    if not re.fullmatch("[a-z]+", a) or not re.fullmatch("[a-z]+", b):
        return False
    if kind == "typo":
        return len(a) == len(b) and sum(x != y for x, y in zip(a, b)) == 1
    if kind == "extra":
        a, b = b, a
    if kind not in ("extra", "missing"):
        return False
    return len(a) == len(b) + 1 and any(a[:i] + a[i+1:] == b for i in range(len(a)))


def windows(row, details, guard):
    text = row["org_sentences"]
    clean = row["org_sentences_pinyin"].split()
    noisy = row["pesedo_pinyin"].split()
    if len(text) != len(clean) or len(noisy) != len(clean):
        return
    kinds = {(d["origin_token"], d["noise_token"]): d["noise_type"] for d in details}
    # No realignment, guessed pronunciations, or synthetic replacement keys.
    # Prefer one long intact span per source sentence, then central changes.
    for n in range(min(8, len(text)), 1, -1):
        for pos in sorted(range(n), key=lambda i: abs(i - (n - 1) / 2)):
            for j, (a, b) in enumerate(zip(clean, noisy)):
                tag = kinds.get((a, b))
                start, end = j - pos, j - pos + n
                if not tag or start < 0 or end > len(text) or not one_letter(a, b, tag):
                    continue
                target = text[start:end]
                if not re.fullmatch("[一-鿿]+", target) or NOISE.search(target):
                    continue
                seq = tuple(clean[start:end])
                actual = noisy[start:end]
                if (sum(x != y for x, y in zip(seq, actual)) != 1 or
                        seq != spell(target) or not guard.safe_target(target)):
                    continue
                correct, keys = "".join(seq), "".join(actual)
                if (not guard.safe_code(correct) or not guard.safe_code(keys) or
                        may_be_abbreviated(seq, keys) or keys in {k for _, k, _ in phonetic(seq)}):
                    continue
                yield tag, keys, target, correct


def keyboard_data(rows, guard):
    types = Counter(row["pseudo_type"] for row in rows)
    sizes = Counter()
    edits = Counter()
    chosen = Counter()
    seen = set()
    sources = set()
    out = []
    for row in rows:
        if row["pseudo_type"] != "invalid" or row["org_sentences"] in sources:
            continue
        sources.add(row["org_sentences"])
        n = int(float(row["noise_num"]))
        if not n:
            sizes["zero"] += 1
            continue
        if not row["pesedo_details"]:
            sizes["no_details"] += 1
            continue
        details = ast.literal_eval(row["pesedo_details"])
        if len(details) != n:
            raise ValueError("Mismatched error count")
        edits.update(x["noise_type"] for x in details)
        for tag, keys, target, clean in windows(row, details, guard):
            if target in seen:
                continue
            seen.add(target)
            out.append(("外部错拼 · " + KIND[tag], keys, target))
            out.append(("配对全拼 · " + KIND[tag], clean, target))
            chosen[tag] += 1
            break
    metrics = dict(source_fields_sha256=FIELDS_SHA, labelled=len(rows), types=types,
                   invalid_exceptions=sizes, annotated=edits, paired=len(seen), selected=chosen)
    return out, metrics


def word_data(path, guard):
    if digest(path) != POOL_SHA:
        raise ValueError("Unexpected MSIME ctx-v1 pool revision")
    out = []
    total = Counter()
    sound = []
    seen = set()
    with path.open(encoding="utf-8") as stream:
        for line in stream:
            row = json.loads(line)
            style, level = row["style"], row["level"]
            total[level + "/" + style] += 1
            if level != "word":
                continue
            keys, target = row["input"], row["gold"]
            if not guard.safe_target(target) or not guard.safe_code(keys):
                continue
            if style == "full":
                # A separate synthetic paired check. Never attribute these
                # generated keys to the source authors or their users.
                seq = spell(target)
                if not seq or "".join(seq) != keys or target in seen or NOISE.search(target):
                    continue
                changes = [(tag, k) for tag, k, _ in phonetic(seq)
                           if guard.safe_code(k) and not may_be_abbreviated(seq, k)]
                if changes:
                    tag, typo = min(changes, key=lambda item:
                                    hashlib.sha256((target + item[1]).encode()).digest())
                    seen.add(target)
                    sound.extend([("合成易混音 · " + tag, typo, target),
                                  ("配对全拼 · " + tag, keys, target)])
                continue
            if style not in ("initials", "mixed"):
                raise ValueError("Unrecognized word style")
            kind = "水杉 · 简拼" if style == "initials" else "水杉 · 混拼"
            out.append((kind, keys, target))
    return out, sound, dict(pool_sha256=POOL_SHA, pool=total, exported=Counter(row[0] for row in out),
                            synthetic_pairs=len(seen), synthetic=Counter(r[0] for r in sound[::2]))


def save_tsv(path, rows):
    if not rows:
        raise ValueError("Nothing to export")
    with path.open("x", encoding="utf-8", newline="") as f:
        writer = csv.writer(f, delimiter="\t", lineterminator="\n")
        writer.writerow(("group", "keys", "target"))
        for label, keys, target in rows:
            if not re.fullmatch("[a-z]{1,63}", keys) or not re.fullmatch("[一-鿿]+", target):
                raise ValueError("Invalid IME probe record")
            writer.writerow((label, keys, target))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--keyboard", type=Path, required=True, help="chinese_error_dataset.csv")
    parser.add_argument("--pool", type=Path, required=True, help="sentences-ctx-v1 pool.jsonl")
    parser.add_argument("--out", type=Path, required=True, help="New, private directory")
    args = parser.parse_args()
    os.umask(0o077)
    if pypinyin.__version__ != "0.55.0":
        raise ValueError("Use pypinyin 0.55.0")
    if args.out.exists():
        raise FileExistsError(args.out)
    guard = Exclusions([])
    keys, keyboard = keyboard_data(load_source(args.keyboard), guard)
    words, sound, msime = word_data(args.pool, guard)
    report = dict(keyboard=keyboard, msime=msime, script=digest(Path(__file__)),
                  helper=digest(Path(__file__).with_name("build_variants.py")),
                  pypinyin=pypinyin.__version__, files={})
    args.out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.out.parent) as tmp:
        stage = Path(tmp) / "evaluation"
        stage.mkdir()
        for name, data in [("Keyboard.tsv", keys), ("Abbreviations.tsv", words),
                           ("Phonetic.tsv", sound)]:
            save_tsv(stage / name, data)
            report["files"][name] = digest(stage / name)
        (stage / "audit.json").write_text(json.dumps(report, ensure_ascii=False, sort_keys=True, indent=2)
                                           + "\n", encoding="utf-8")
        stage.rename(args.out)
    print(json.dumps(report, ensure_ascii=False))


if __name__ == "__main__":
    main()
