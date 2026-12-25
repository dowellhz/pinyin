"""Generate labelled noisy spellings from LCCC-base training text only.

No input engine, user log, model output or evaluation score is needed.
"""
import argparse
from collections import Counter, defaultdict
import csv
from functools import lru_cache
import gzip
import hashlib
import json
import os
from pathlib import Path
import random
import re
import sys
import tempfile

import pypinyin
from pypinyin.constants import PINYIN_DICT
from pypinyin.contrib.tone_convert import to_normal

ROOT = Path(__file__).resolve().parents[2]
CHAT_SHA = "2162e0ed923fba62329cabf7e1493fbe59248afc94a62508e4abdea61e624627"
TRAIN_END = 6_400_000
HAN = re.compile(r"[\u4e00-\u9fff]{3,8}")
CUT = re.compile(r"[。！？!?,，；;：、…~～\n]+")
NOISE = re.compile(
    r"(.)\1\1|(.{2,4})\2\2|转发|回复|抽奖|互粉|微博|链接|点击|扫码|加群|求粉|网页|加微|网盘|"
    r"私信|地址|联系|学号|银行卡|密码|验证|车牌|账号|电话|手机号码|微信号|身份证|收货|关注我|"
    r"广告|操你|傻逼|煞笔|你妈|去死|我操|我艹|卧槽|尼玛|妈的|滚蛋|妈逼|色情|裸聊|"
    r"[A-Za-z0-9０-９@＠#＃]|[一二三四五六七八九〇零]{4}"
)
LEGAL = frozenset(to_normal(x.lower()) for v in PINYIN_DICT.values() for x in v.split(","))
# Restrict replacements to valid syllables. n, m, hm and ng do not represent
# ordinary complete spellings for these experiments.
LEGAL = frozenset(s for s in LEGAL if re.fullmatch("[a-z]{1,6}", s) and s not in {"n", "m", "hm", "ng"})
PAIRS = {"z-zh": ("z", "zh"), "c-ch": ("c", "ch"), "s-sh": ("s", "sh"),
         "an-ang": ("an", "ang"), "en-eng": ("en", "eng"), "in-ing": ("in", "ing")}
# Quotas cover failure modes equally. They are not estimated user frequencies.
WEIGHTS = {
    "initials": {"first": 3, "digraph": 1},
    "mixed": {"full-head": 1, "full-tail": 1, "interleave": 1, "partial": 1},
    "keyboard": {key: 1 for key in ("omit", "repeat", "swap", "adjacent", "diagonal", "insert")},
    "phonetic": {key: 1 for key in PAIRS},
}
KEYS = {c:(i + offset, y) for y, (row, offset) in enumerate(
    [("qwertyuiop", 0), ("asdfghjkl", 0.25), ("zxcvbnm", 0.75)]) for i, c in enumerate(row)}


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def js(v):
    return json.dumps(v, sort_keys=True, ensure_ascii=False, separators=(",", ":"))


def read_exclusions(path):
    with path.open(encoding="utf-8-sig") as stream:
        if path.suffix.lower() != ".tsv":
            for line in stream:
                if line.strip():
                    yield json.loads(line)
            return
        for row in csv.reader(stream, delimiter="\t"):
            if not row or row[0].startswith("#") or row[:3] == ["group", "keys", "target"]:
                continue
            # Also accept headerless TSVs. Err on the side of excluding terms.
            for value in row:
                if re.fullmatch(r"[a-z]{1,63}", value):
                    yield {"keys": value}
                elif re.fullmatch(r"[\u4e00-\u9fff]+", value):
                    yield {"target": value}


class Exclusions:
    """A rejection filter, never a source of training examples."""
    def __init__(self, paths):
        self.codes, self.targets, self.docs = set(), set(), set()
        hashes = set()
        for path in paths:
            hashes.add(digest(path))
            for row in read_exclusions(path):
                if not isinstance(row, dict):
                    continue
                target = row.get("target") or row.get("gold")
                if target:
                    self.targets.update((target, (row.get("context") or "") + target))
                for key in ("keys", "clean", "full", "spelling", "input"):
                    s = row.get(key)
                    if isinstance(s, str):
                        self.codes.add(s)
                for key in ("id", "unit", "source_id"):
                    match = re.match(r"^(?:chat|dialog|phrase)/([0-9]+)(?:/|$)", str(row.get(key, "")))
                    if match:
                        self.docs.add(int(match.group(1)))
        self.identity = hashlib.sha256(js(sorted(hashes)).encode()).hexdigest()
        self.count = len(hashes)
        reserved = json.loads((ROOT / "Resources/name-scores.json").read_text())["readings"]
        self.reserved_words = tuple(max(v, key=v.get) for v in reserved.values())
        self.reserved_keys = tuple(reserved)

    def safe_code(self, key):
        return key not in self.codes and not any(x in key for x in self.reserved_keys)

    def safe_target(self, text):
        return text not in self.targets and not any(x in text for x in self.reserved_words)


def spell(text):
    seq = pypinyin.lazy_pinyin(text, style=pypinyin.Style.NORMAL, strict=True)
    if len(seq) == len(text) and all(k in LEGAL for k in seq) and len("".join(seq)) <= 63:
        return tuple(seq)
    return ()


@lru_cache(maxsize=1024)
def sounds(s):
    out = {}
    for tag, (short, long) in PAIRS.items():
        if len(short) == 1:
            if s.startswith(long):
                candidate = short + s[len(long):]
            elif s.startswith(short):
                candidate = long + s[len(short):]
            else:
                continue
        elif s.endswith(long):
            candidate = s[: - len(long)] + short
        elif s.endswith(short):
            candidate = s[: - len(short)] + long
        else:
            continue
        if candidate in LEGAL:
            out[tag] = candidate
    return out


def phonetic(seq):
    for i, s in enumerate(seq):
        for tag, replacement in sounds(s).items():
            yield tag, "".join(seq[:i] + (replacement,) + seq[i + 1:]), i


def may_be_abbreviated(seq, code):
    """Match all full/initial/zh-ch-sh paths, including ambiguous boundaries."""
    offsets = {0}
    for syllable in seq:
        choices = {syllable, syllable[0]}
        if syllable.startswith(("zh", "ch", "sh")):
            choices.add(syllable[:2])
        offsets = {i + len(part) for i in offsets for part in choices if code.startswith(part, i)}
        if not offsets:
            return False
    return len(code) in offsets


def mixed_shape(mask):
    if set(mask) != {"0", "1"}:
        return None
    changes = sum(a != b for a, b in zip(mask, mask[1:]))
    if changes == 1:
        return "full-head" if mask[0] == "1" else "full-tail"
    return "interleave" if changes == len(mask) - 1 else "partial"


def abbreviate(seq, tag, rng):
    if tag == "first":
        return "".join(s[0] for s in seq), ""
    if tag == "digraph":
        code = "".join(s[:2] if s.startswith(("zh", "ch", "sh")) else s[0] for s in seq)
        if len(code) == len(seq):
            return None
        return code, ""
    eligible = [i for i, s in enumerate(seq) if len(s) > 1]
    if len(eligible) < 2:
        return None
    if tag == "full-head":
        full = eligible[:rng.randrange(1, len(eligible))]
    elif tag == "full-tail":
        full = eligible[rng.randrange(1, len(eligible)):]
    elif tag == "interleave":
        if len(eligible) < 3:
            return None
        full = eligible[rng.randrange(2)::2]
    elif tag == "partial":
        if len(eligible) < 4:
            return None
        # Reject masks already covered by one of the other three shapes.
        for _ in range(12):
            full = rng.sample(eligible, rng.randrange(1, len(eligible)))
            if mixed_shape("".join("1" if i in full else "0" for i in eligible)) == tag:
                break
        else:
            return None
    else:
        raise ValueError(tag)
    mask = "".join("1" if i in full or len(s) == 1 else "0" for i, s in enumerate(seq))
    return "".join(s if keep == "1" else s[0] for s, keep in zip(seq, mask)), mask


@lru_cache(maxsize=64)
def neighbors(c, diagonal):
    x, y = KEYS[c]
    return tuple(k for k, (a, b) in KEYS.items() if
                 (abs(y - b) == 1 and abs(x - a) < 1 if diagonal else y == b and abs(x - a) == 1))


def key_edit(key, tag, pos, other=None):
    c = key[pos]
    before, after = key[:pos], key[pos + 1:]
    if tag == "swap":
        return before + after[0] + c + after[1:] if after and after[0] != c else None
    if tag == "repeat":
        return before + c + c + after
    if tag == "omit":
        return before + after
    if tag in ("adjacent", "diagonal", "insert"):
        if other not in neighbors(c, tag == "diagonal"):
            return None
        return before + other + (c if tag == "insert" else "") + after
    raise ValueError(tag)


def variant(seq, category, tag, rng, sign=""):
    key = "".join(seq)
    if category in ("initials", "mixed"):
        answer = abbreviate(seq, tag, rng)
        if answer:
            code, mask = answer
            return code, {"mask": mask} if mask else {}
        return None
    sound = list(phonetic(seq))
    if category == "phonetic":
        choices = [(out, {"syllable": i}) for op, out, i in sound
                   if op == tag and (not sign or (len(out) > len(key)) == (sign == "+"))
                   and not may_be_abbreviated(seq, out)]
        return rng.choice(choices) if choices else None
    if category != "keyboard":
        raise ValueError(category)
    blocked = {out for _, out, _ in sound}
    for i in rng.sample(range(len(key)), min(len(key), 10)):
        other = None
        if tag in ("adjacent", "diagonal", "insert"):
            options = neighbors(key[i], tag == "diagonal")
            if not options:
                continue
            other = rng.choice(options)
        code = key_edit(key, tag, i, other)
        if tag == "insert" and i and other == key[i - 1]:
            continue
        if tag == "omit" and may_be_abbreviated(seq, code):
            continue
        if code and code not in blocked and len(code) <= 63:
            return code, {"letter": i}
    return None


def targets(turns):
    for turn in turns:
        text = turn.replace(" ", "")
        if NOISE.search(text):
            continue
        for part in CUT.split(text):
            if HAN.fullmatch(part) and len(set(part)) >= min(3, len(part)):
                yield part


def quotas(count):
    if count <= 0 or count % 12:
        raise ValueError("Per-category sample count must be a positive multiple of 12")
    return {(category, op):count * w // sum(weights.values()) for category, weights in WEIGHTS.items()
            for op, w in weights.items()}


def bucket(text):
    return "3-4" if len(text) <= 4 else "5-8"


def plan(count):
    # 40% short phrases, 60% medium ones. Keep both directions of every
    # confusion family in each bucket. The quotas deliberately stress rare edits.
    if count <= 0 or count % 60:
        raise ValueError("Per-category sample count must be a positive multiple of 60")
    groups = {}
    for band, n in [("3-4", count * 2 // 5), ("5-8", count * 3 // 5)]:
        targets = {}
        for (category, op), number in quotas(n).items():
            if category == "phonetic":
                for sign in ("+", "-"):
                    targets[category, op, sign] = number // 2
            else:
                targets[category, op, ""] = number
        groups[band] = targets
    return groups


def generate(chat, blocked, count, seed, max_docs):
    rng = random.Random(seed)
    remaining = plan(count)
    seen = set()
    with gzip.open(chat, "rt", encoding="utf-8") as stream:
        for doc, line in enumerate(stream):
            if not remaining:
                return
            if doc >= max_docs:
                break
            if doc in blocked.docs:
                continue
            options = list(dict.fromkeys(targets(json.loads(line))))
            rng.shuffle(options)
            for text in options:
                band = bucket(text)
                if band not in remaining or text in seen or not blocked.safe_target(text):
                    continue
                seq = spell(text)
                clean = "".join(seq)
                if not seq or not blocked.safe_code(clean):
                    continue
                tags = list(remaining[band])
                rng.shuffle(tags)
                for category, op, sign in tags:
                    item = variant(seq, category, op, rng, sign)
                    if not item:
                        continue
                    key, detail = item
                    if key == clean or not blocked.safe_code(key):
                        continue
                    yield {"unit": f"chat/{doc}", "target": text, "syllables": seq, "clean": clean,
                           "keys": key, "category": category, "edit": op, **detail}
                    seen.add(text)
                    remaining[band][category, op, sign] -= 1
                    if not remaining[band][category, op, sign]:
                        del remaining[band][category, op, sign]
                        if not remaining[band]:
                            del remaining[band]
                    break
                else:
                    continue
                break  # one example per original conversation
    if remaining:
        raise ValueError(f"Not enough independent examples: {remaining}")


def valid_row(r):
    """Check that the labelled perturbation exactly explains the emitted keys."""
    seq = tuple(r["syllables"])
    tag, cat, key = r["edit"], r["category"], r["keys"]
    clean = "".join(seq)
    if (not HAN.fullmatch(r["target"]) or not all(x in LEGAL for x in seq) or cat not in WEIGHTS
            or clean != r["clean"] or clean == key or not re.fullmatch("[a-z]{1,63}", key)
            or tag not in WEIGHTS[cat] or len(seq) != len(r["target"])):
        return False
    if cat == "phonetic":
        return (tag, key, r.get("syllable")) in set(phonetic(seq)) and not may_be_abbreviated(seq, key)
    if cat == "keyboard":
        i = r.get("letter")
        if type(i) is not int or not 0 <= i < len(clean) or may_be_abbreviated(seq, key):
            return False
        other = key[i] if tag in ("adjacent", "diagonal", "insert") and i < len(key) else None
        if tag == "insert" and i and other == clean[i - 1]:
            return False
        return key_edit(clean, tag, i, other) == key and key not in {s for _, s, _ in phonetic(seq)}
    if cat == "initials":
        return abbreviate(seq, tag, None) == (key, "")
    mask = r.get("mask", "")
    if len(mask) != len(seq) or any(b != "1" for s, b in zip(seq, mask) if len(s) == 1):
        return False
    if mixed_shape("".join(b for s, b in zip(seq, mask) if len(s) > 1)) != tag:
        return False
    return key == "".join(s if b == "1" else s[0] for s, b in zip(seq, mask))


def audit(path, blocked, count, max_docs=TRAIN_END):
    docs, words, codes = set(), set(), set()
    counts = Counter()
    expected = plan(count)
    sizes = defaultdict(Counter)
    directions = Counter()
    with gzip.open(path, "rt", encoding="utf-8") as stream:
        for line in stream:
            row = json.loads(line)
            doc = int(row["unit"].split("/")[1])
            word = row["target"]
            cat, op = row["category"], row["edit"]
            if not (0 <= doc < max_docs and row["unit"] == f"chat/{doc}"
                    and doc not in docs and doc not in blocked.docs and word not in words
                    and tuple(row["syllables"]) == spell(word)
                    and blocked.safe_target(word) and blocked.safe_code(row["clean"])
                    and blocked.safe_code(row["keys"]) and valid_row(row)):
                raise ValueError("Excluded, duplicate or malformed training example")
            docs.add(doc)
            words.add(word)
            codes.add(row["keys"])
            counts[cat, op] += 1
            band = bucket(word)
            sizes[cat][band] += 1
            sign = ""
            if cat == "phonetic":
                i = row["syllable"]
                s = row["syllables"][i]
                sign = "+" if len(sounds(s)[op]) > len(s) else "-"
                directions[op + " " + sign] += 1
            expected[band][cat, op, sign] -= 1
    if counts != quotas(count) or any(any(b.values()) for b in expected.values()):
        raise ValueError("Incomplete perturbation coverage")
    return dict(rows=sum(counts.values()), documents=len(docs), targets=len(words), spellings=len(codes),
                lengths=sizes, counts={cat: {op: counts[cat, op] for op in weights} for cat, weights in WEIGHTS.items()},
                directions=directions)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--chat", type=Path, default=ROOT / "build/qp-train/sources/chat.gz")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--exclude", type=Path, nargs="+", required=True, help="Held-out JSONL, .labels or TSV files")
    parser.add_argument("--per-type", type=int, default=30000)
    parser.add_argument("--seed", type=int, default=20261225)
    parser.add_argument("--docs", type=int, default=TRAIN_END)
    args = parser.parse_args()
    os.umask(0o077)
    if pypinyin.__version__ != "0.55.0" or not 0 < args.docs <= TRAIN_END or digest(args.chat) != CHAT_SHA:
        raise ValueError("Use pypinyin 0.55.0, the expected LCCC-base archive and training-only document range")
    plan(args.per_type)
    if args.out.exists():
        raise FileExistsError(args.out)
    guard = Exclusions(args.exclude)
    if not guard.codes or not guard.targets:
        raise ValueError("Supply evaluation data with keys and targets")
    print("Rejected set sizes", len(guard.docs), len(guard.targets), len(guard.codes), flush=True)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.out.parent) as tmp:
        pack = Path(tmp) / "pack"
        pack.mkdir()
        path = pack / "variants.jsonl.gz"
        with gzip.GzipFile(filename=str(path), mode="wb", compresslevel=6, mtime=0) as stream:
            for i, r in enumerate(generate(args.chat, guard, args.per_type, args.seed, args.docs), 1):
                stream.write((js(r) + "\n").encode())
                if i % 10000 == 0:
                    print("generated", i, flush=True)
        metrics = audit(path, guard, args.per_type, args.docs)
        meta = dict(schema=2, source="silver/lccc: lccc_base_train.jsonl.gz", source_sha256=CHAT_SHA,
                  revision="5bd582fa28cd7143f2f9c852e08e23089d677c44", python=sys.version.split()[0],
                  exclusions_sha256=digest(ROOT / "Resources/name-scores.json"),
                  synthetic=True, seed=args.seed, max_docs=args.docs, per_type=args.per_type,
                  pypinyin=pypinyin.__version__, guard_digest=guard.identity, guard_sources=guard.count,
                  excluded_targets=len(guard.targets), excluded_spellings=len(guard.codes), excluded_dialogues=len(guard.docs),
                  script=digest(Path(__file__)), output=digest(path), **metrics)
        (pack / "manifest.json").write_text(json.dumps(meta, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        (pack / "LCCC-LICENSE").write_bytes((ROOT / "Resources/Smart/LCCC-LICENSE").read_bytes())
        pack.rename(args.out)
        print("verified", metrics["rows"], meta["output"], flush=True)


if __name__ == "__main__":
    main()
