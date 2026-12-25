"""Prepare a local sample from UD Chinese GSDSimp, without any IME dictionary.
Derived from https://github.com/UniversalDependencies/UD_Chinese-GSDSimp
under CC BY-SA 4.0. Retain attribution and license when sharing derived data.
"""
import csv
import hashlib
import re
import sys
import unicodedata
from pathlib import Path

BLOB = "bba817038c0745be1f3c904597d56dea6422383f"
BANDS = ["单词 2–4 字", "短句 5–8 字", "长句 9–14 字"]


def latin(s):
    text = unicodedata.normalize("NFD", s.lower()).replace("u\u0308", "v")
    return "".join(c for c in text if not unicodedata.combining(c) and c not in "'’ ")


def candidates(block):
    segments = [[]]
    words = []
    for line in block.splitlines():
        if line.startswith("#"):
            continue
        f = line.split("\t")
        if f[3] == "PUNCT":
            segments.append([])
            continue
        value = next((part[9:] for part in f[9].split("|") if part.startswith("Translit=")), "")
        key = latin(value)
        if not re.fullmatch("[一-鿿]+", f[1]) or not re.fullmatch("[a-z]+", key):
            segments[-1].append(None)
            continue
        token = f[1], key
        segments[-1].append(token)
        if 2 <= len(f[1]) <= 4 and f[3] in {"NOUN", "VERB", "ADJ"}:
            words.append((0, *token))
    for segment in segments:
        if not segment or None in segment:
            continue
        text = "".join(t[0] for t in segment)
        key = "".join(t[1] for t in segment)
        if 5 <= len(text) <= 14 and len(key) <= 63:
            yield 1 if len(text) <= 8 else 2, text, key
    yield from words


def sample(source, exclude, *, seed=20261225):
    raw = source.read_bytes()
    if hashlib.sha1(b"blob %d\0" % len(raw) + raw).hexdigest() != BLOB:
        raise ValueError("Unexpected UD Chinese GSDSimp train file")
    seen, used = set(), set()
    for file in exclude:
        with file.open(encoding="utf-8") as f:
            for t in csv.DictReader(f, delimiter="\t"):
                seen.update([t["target"], t["keys"], t.get("clean")])
                if re.fullmatch(r"T[0-9]{4}", t.get("id", "")):
                    used.add(int(t["id"][1:]))
    pool = []
    for n, block in enumerate(raw.decode().strip().split("\n\n"), 1):
        for band, text, key in candidates(block):
            order = hashlib.sha256(f"{seed}/{n}/{text}/{key}".encode()).digest()
            pool.append((order, band, n, text, key))
    for band in (2, 1, 0):
        count = 0
        for _, kind, n, text, key in sorted(pool):
            if kind != band or n in used or key in seen or text in seen:
                continue
            yield f"T{n:04d}", BANDS[band], "", key, text
            used.add(n)
            seen.update([key, text])
            count += 1
            if count == 100:
                break
        if count != 100:
            raise ValueError("Insufficient samples")


if __name__ == "__main__":
    data = list(sample(Path(sys.argv[1]), list(map(Path, sys.argv[3:]))))
    with Path(sys.argv[2]).open("w", encoding="utf-8", newline="") as out:
        w = csv.writer(out, delimiter="\t", lineterminator="\n")
        w.writerow(("id","group","context","keys","target"))
        w.writerows(data)
