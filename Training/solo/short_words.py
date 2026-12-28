"""Build the offline short-word index from open readings and training counts.

The base index uses dictionary readings and pretraining counts. Frequent
short tokens and complete utterances can fill holes in the base index.
"""
from __future__ import annotations

import argparse
from collections import Counter, defaultdict
import gzip
import itertools
import json
import math
from pathlib import Path
import re
import struct

from .transitions import ROOT, VOCAB, digest, schedule

CHAT = "2162e0ed923fba62329cabf7e1493fbe59248afc94a62508e4abdea61e624627"
JIEBA = "7197c3211ddd98962b036cdf40324d1ea2bfaa12bd028e68faa70111a88e12a8"
DATA_TABLES = ("base", "common", "phrases", "places", "spoken", "domains", "online", "colloquial")
HAN = re.compile("[一-鿿]{2,4}")
SOUND = re.compile("[a-z]{1,6}")
BREAK = re.compile("[^一-鿿]+")
CHAT_ROWS = 6_400_000
# Filter social-media spam invitations, repeated characters and insults from
# unattested corpus supplements while keeping everyday vocabulary intact.
NOISE = re.compile(
    r"(.)\1\1|抽奖|加群|求粉|互粉|微博号|同城交友|私信我|上车群|微信号|关注我|"
    r"操你|傻逼|傻比|煞笔|你妈的|你麻痹|妈逼|滚你|去死|卧槽|我操|我艹|艹尼玛|"
    r"妈蛋|尼玛|他妈|屌丝|妈呀操|色情|裸聊"
)


def entries(folder=None):
    base_dir = Path(folder) if folder is not None else (ROOT / "Data")
    for name in DATA_TABLES:
        path = base_dir / (name + ".tsv")
        if not path.is_file():
            raise ValueError(f"Missing open lexicon table: {path}")
        yield path


def readings(files):
    words = {}
    for path in files:
        with path.open(encoding="utf-8-sig") as f:
            for line in f:
                fields = line.rstrip("\r\n").split("\t")
                if len(fields) != 3 or not HAN.fullmatch(fields[0]) or not fields[2].isdecimal():
                    continue
                word, reading, weight = fields
                sounds = tuple(reading.split())
                if len(sounds) != len(word) or not all(SOUND.fullmatch(s) for s in sounds):
                    continue
                key = word, sounds
                words[key] = max(words.get(key, 0), int(weight))
    return words


def dialogue_counts(lines, ids, counts):
    # Segmented frequency and document frequency serve different purposes.
    # The former calibrates existing readings. A repetition in a single
    # conversation must not suffice to add a new suggestion.
    tokens, clauses = Counter(), Counter()
    for line in lines:
        words, parts = set(), set()
        for turn in json.loads(line):
            parts.update(s for s in BREAK.split(turn.replace(" ", "")) if 2 <= len(s) <= 4)
            for word in turn.split():
                i = ids.get(word)
                if i is not None:
                    counts[i] += 1
                if 2 <= len(word) <= 4 and HAN.fullmatch(word):
                    words.add(word)
        tokens.update(words)
        clauses.update(parts)
    return tokens, clauses


def count_dialogue(path, ids, counts):
    if digest(path) != CHAT:
        raise ValueError("Unexpected dialogue file")
    # Same boundary as the 8M training split. Do not read the held-out tail.
    with gzip.open(path, "rb") as f:
        return dialogue_counts(itertools.islice(f, CHAT_ROWS), ids, counts)


def matcher(words, tokens):
    import ahocorasick

    # Map the 8M vocabulary to BMP code units. BOS/EOS, padding and unknown
    # are never in a pattern, so matches cannot cross clause boundaries.
    if len(tokens) > 0xd800 or not ahocorasick.unicode:
        raise ValueError("Need a BMP vocabulary and Unicode pyahocorasick")
    encode = {s: chr(i) for i, s in enumerate(tokens) if i >= 4}
    trie = ahocorasick.Automaton()
    for i, word in enumerate(words):
        if all(c in encode for c in word):
            trie.add_word("".join(encode[c] for c in word), i)
    trie.make_automaton()
    return trie


def train(root, chat, words):
    shards = schedule()
    trie = matcher(words, json.loads(VOCAB.read_text())["tokens"])
    counts = [0] * len(words)
    for name, desc in sorted(shards.items()):
        source = desc["source"]
        directory = "train" if source in ("chat", "web") else "extra/train"
        path = root / directory / (name + ".u16.gz")
        if digest(path) != desc["sha"]:
            raise ValueError(f"Invalid training shard {name}")
        with gzip.open(path, "rb") as f:
            stream = f.read().decode("utf-16-le")
        if len(stream) != desc["tokens"] + desc["rows"]:
            raise ValueError(f"Wrong token count for {name}")
        weight = 3 if source in ("chat", "talk") else 1
        for _, i in trie.iter(stream):
            counts[i] += weight
        print(name, flush=True)
    tokens = [0] * len(words)
    del trie, stream
    dialogue = count_dialogue(chat, {w: i for i, w in enumerate(words)}, tokens)
    return dict(zip(words, zip(counts, tokens))), dialogue


def frequencies(path):
    if digest(path) != JIEBA:
        raise ValueError("Expected dict.txt from jieba 0.42.1")
    result = {}
    with path.open(encoding="utf8") as f:
        for line in f:
            word, count, _ = line.split()
            if len(word) == 2:
                result[word] = int(count)
    return result


def select(lexicon, counts, written):
    # Log-space interpolation limits the effect of a single high-volume
    # source. Longer words have naturally lower counts and fewer collisions.
    curated = readings([ROOT / "Data/phrases.tsv"])
    totals = Counter()
    for (word, _), prior in lexicon.items():
        totals[word] += prior + 1
    for (word, sounds), prior in lexicon.items():
        seen, spoken = counts[word]
        # Corpus counts have no pinyin. Split their mass across readings
        # instead of attributing every occurrence to every pronunciation.
        share = (prior + 1) / totals[word]
        lex, occurrence, dialogue = map(math.log1p, (prior, seen * share, spoken * share))
        score = .3 * lex + .5 * occurrence + .2 * dialogue + .55 * (len(word) - 2)
        # The segmenter splits many everyday phrases into single characters.
        # Absence of a word is not evidence against its full spelling.
        exact = 0
        if len(word) == 2:
            exact = score
            if written.get(word):
                book = math.log1p(written[word] * share) + 4
                exact = .2 * (lex + dialogue + book) + .4 * occurrence
        # Technical terms are often absent from dialogue, even when they
        # are strong explicit shortcuts in the base lexicon.
        floor = math.log1p(curated.get((word, sounds), 0)) - 1.5
        score = max(score, floor)
        if max(score, exact) >= 6.5 or prior >= (10_000 if len(word) == 2 else 50_000):
            yield word, sounds, min(255, round(16 * score)), min(255, round(16 * exact))


def supplemented(rows, lexicon, tokens, clauses):
    """Keep curated scores intact. Only fill missing, attested readings."""
    import pypinyin

    if pypinyin.__version__ != "0.55.0":
        raise ValueError("Expected pypinyin 0.55.0")
    included = set()
    for row in rows:
        included.add(row[:2])
        yield row

    main = {}
    supported, frequency = set(), Counter()
    for (word, sounds), weight in lexicon.items():
        if word not in main or weight > main[word][0]:
            main[word] = weight, sounds
        supported.update(zip(word, sounds))
        frequency.update(word)

    # Short two-letter keys have more collisions. Demand three times the
    # normal number of distinct conversations before adding a two-Han word.
    def eligible(counter, minimum):
        for word, count in counter.items():
            if count >= minimum * (3 if len(word) == 2 else 1):
                yield word, count

    evidence = dict(eligible(tokens, 60))
    for word, count in eligible(clauses, 14):
        evidence[word] = max(evidence.get(word, 0), count)
    for word, count in sorted(evidence.items()):
        if not HAN.fullmatch(word) or len(set(word)) < 2 or NOISE.search(word):
            continue
        if word in main:
            sounds = main[word][1]
            if (word, sounds) in included:
                continue
        else:
            sounds = tuple(pypinyin.lazy_pinyin(word))
            if len(sounds) != len(word) or any(
                    (c, s) not in supported or frequency[c] < 3 for c, s in zip(word, sounds)):
                continue
        score = .72 * math.log1p(count) + 2.4 + .5 * (len(word) - 2)
        if len(word) == 2:
            score -= .55
        value = min(255, round(16 * score))
        yield word, sounds, value, value if len(word) == 2 else 0


def letters(s):
    code = 0
    for c in s:
        code = (code << 5) | (ord(c) - 96)
    return code


def pack(rows):
    """QPS1. Each reading appears once regardless of its 2^length spellings."""
    rows = list(rows)
    if not 0 < len(rows) <= 1_000_000:
        raise ValueError("Invalid short index size")
    slots = {}
    sizes = Counter()
    for s in sorted({s for _, sounds, _, _ in rows for s in sounds}):
        if not SOUND.fullmatch(s) or sizes[s[0]] >= 63:
            raise ValueError("Invalid or too many syllables for one initial")
        sizes[s[0]] += 1
        slots[s] = sizes[s[0]]
    groups = defaultdict(list)
    for word, sounds, score, exact in rows:
        if (not HAN.fullmatch(word) or len(word) != len(sounds) or not 0 <= score <= 255
                or not 0 <= exact <= 255 or (len(word) != 2 and exact)):
            raise ValueError("Invalid short word")
        group = letters("".join(s[0] for s in sounds))
        spelling = sum(slots[s] << (6 * i) for i, s in enumerate(sounds))
        # Bits 16..23 are spare on two-syllable records.
        groups[group].append((-score, word, spelling | (exact << 16)))
    output = bytearray(struct.pack("<4sIII", b"QPS1", len(slots), len(groups), len(rows)))
    for s in sorted(slots, key=letters):
        output.extend(struct.pack("<II", letters(s), slots[s]))
    records = bytearray()
    for initials, items in sorted(groups.items()):
        if len(items) > 4096:
            raise ValueError("Short index group exceeds the runtime limit")
        output.extend(struct.pack("<II", initials, len(records) // 12))
        for negative, word, spelling in sorted(items):
            records.extend(struct.pack("<I8s", (-negative << 24) | spelling, word.encode("utf-16-le")))
    return bytes(output + records)


def calibrate_homophones(rows, lm_scores, clauses=None, alpha=0.38):
    """Calibrate 2-character exact full-pinyin scores among homophones using offline LM log-probs."""
    rows = list(rows)
    if not lm_scores:
        return rows
    clauses = clauses or {}
    rows_map = {}
    by_reading = defaultdict(list)
    for word, sounds, score, exact in rows:
        key = (word, sounds)
        rows_map[key] = [score, exact]
        if len(word) == 2:
            by_reading[sounds].append(key)
    for sounds, keys in by_reading.items():
        scored = [k for k in keys if k[0] in lm_scores and rows_map[k][1] > 0]
        if len(scored) < 2:
            continue
        orig_max = max(rows_map[k][1] for k in scored)
        raw_vals = {}
        for k in scored:
            w = k[0]
            cc = clauses.get(w, 0)
            bonus = 2.6 * math.log1p(cc / 45.0) if cc >= 90 else 0.0
            raw_vals[k] = (1.0 - alpha) * float(rows_map[k][1]) + alpha * (32.0 * lm_scores[w]) + bonus
        shift = float(orig_max) - max(raw_vals.values())
        for k in scored:
            rows_map[k][1] = max(1, min(255, round(raw_vals[k] + shift)))
    return [(w, s, v[0], v[1]) for (w, s), v in rows_map.items()]


def load_lm_scores(path):
    scores = {}
    with Path(path).open(encoding="utf-8") as f:
        for line in f:
            parts = line.rstrip("\n").split("\t")
            if len(parts) >= 3:
                scores[parts[0]] = 0.45 * float(parts[1]) + 0.55 * float(parts[2])
            elif len(parts) == 2:
                scores[parts[0]] = float(parts[1])
    return scores


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data-dir", type=Path, default=ROOT / "Data", help="Open MIT lexicon directory")
    parser.add_argument("--root", type=Path, required=True, help="8M pretraining shard directory")
    parser.add_argument("--chat", type=Path, required=True, help="LCCC-base training gz")
    parser.add_argument("--jieba", type=Path, required=True, help="jieba 0.42.1 dict.txt")
    parser.add_argument("--lm-scores", type=Path, help="Optional offline pretraining LM score table")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    lexicon = readings(entries(args.data_dir))
    written = frequencies(args.jieba)
    counts, dialogue = train(args.root, args.chat, sorted({word for word, _ in lexicon}))
    base = select(lexicon, counts, written)
    rows = list(supplemented(base, lexicon, *dialogue))
    if args.lm_scores:
        rows = calibrate_homophones(rows, load_lm_scores(args.lm_scores), dialogue[1])
    data = pack(rows)
    with args.out.open("xb") as f:
        f.write(data)
    print(f"{len(data)} bytes, {digest(args.out)}")


if __name__ == "__main__":
    main()
