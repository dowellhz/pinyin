"""Reproduce the local, answer-blind short-word comparison from public sources."""
import argparse
from collections import defaultdict
from functools import lru_cache
import gzip
import hashlib
from itertools import islice, product
import json
from pathlib import Path
import random
import re

from .short_words import CHAT, HAN, SOUND
from .transitions import ROOT, digest

UD = {
    "train": "afa9d230acde5173c779d9a1b270a1da0c2174df47fbc74151c4c9958d113d02",
    "dev": "bd494a95dc3ba35005141daf44f35f51b5bc3497c6921fc2af419313e01857b1",
}
UD_TEST = "5af5c5b74afb334f2d4f6e95e32764a22569c809726edaa2be59761616452f0b"
POSITIONS = "59ee3b1421e7dc16eb843365451f71317ca71530fabd84d7a5dd57ff9b8f2022"
WEB = "3e43fefabc3ee500f9874655ece1776f96b81568cf33e0a6376835425ce42598"
FRESH = "7d1d433b48243ed89902806a517cbdba1bb7fe417819c529dc58d10f9fe762a3"
PAIRS = "6d916fd61b5603958fdb20aaa737d4adebd4bb7ca213ca56fdc4cf7f79625569"
CONFIRM = "ca594998d4ad8c5ae3d1374c46095f758fd6944dc0f64f5caf0de2746ea79f55"
USAGE = "9b7eee1e2a19c92d57ff024cac72679e06188e40e4054c70be74e1fc6a3054e3"
INPUTS = {
    "usage": "44c0f30bd164d06943a50c4ca957ebc58dfb98dbdf10220b973ea766707d29f7",
    "dev": "5be03a13af4731af7c5a273d0e2e72db9eac6a819807dfe6de23ef82f2e94ab9",
    "test": "1d717581fb95705f0b0679de60b3d57127841666c807aa7ff049b184bbc26169",
    "extra": "32ec7bdead20b8b91e7139417a1835c538e2dac7b5efebc65fcb0ade88928f89",
    "hold-regular": "a62159a41b0806507ae916585d9acecfd7a5d1f1933cc91d3c2a29bd2c093719",
    "hold-new": "8e2f139e217d04febddfbaff5a619919e66fb85dbe50c57166f795450e451312",
    "frequent": "75efd6bd8d950952cccb2ea1f4fa446308ec4eb7400ae63612bcd6ccdb1e67c8",
    "unique": "b677c06e792dfc49cf7b765eaf0892838c7bdf1dc5d967a965339f42142dd8ed",
    "mistakes": "4a183ae9a4bf1777b84cc7cf3565f8f1172c8800d25f71259218d51dd17ea544",
    "confirm-frequent": "01a1e97360589d1967960c034df33ac55fde75c33976a638f459305f48a74af7",
    "confirm-unique": "2a0d44ab977fbc56982301a4a1c841bc5a0800c5807351d623a1144b24b8b508",
    "confirm-mistakes": "c1c72581adeb43ad7e1da68acfa1d759f46311fa501f9381501ee928933cf880",
}
LABELS = {
    "usage": "589df2b59b3a55101d6f553cd38f03e52c0483a82073d49fb2438c3b51bedd31",
    "dev": "f4f745673e14b180e5c2ff1daf6337dffba10fb837fb6f30d191f2a40fa5ceb5",
    "test": "ffd0e3670900d188d2fbc460516278a8f6675112d430bfe3fe62cb067892b50f",
    "extra": "42b8d8bcb5e464b840c215499f0ed09a647d2fed8ffa0d534b8b1da1a44bc7d6",
    "hold-regular": "333e12ea81552b48508a41218d5dd86766f16ac9be125c1fe33225b5e54a0d7e",
    "hold-new": "2f20173d097aa3f2f3f0c0a337d0e1b494231d493ae205948c202af3192972c2",
    "frequent": "0eb4b2b2b083b643c7b08214a37c72cb3581c0e6fcd37ce524deb2f41d16e30f",
    "unique": "c6cdfe82b2ea9692a58e8e563ea5dbaaf3a4fcac60661e0c448bd5c1ebc978dd",
    "mistakes": "35a8d9ae90ee32387cd99d09f885fa5cc7dcd97d2b6c62727d782c2840ad3bcc",
    "confirm-frequent": "381637a74c6a6060834826475d14a798d4b1272a791bd63955adbe76f51fdfd9",
    "confirm-unique": "cd34547165afe5eaf2879761629462dcb742bcf42af4ea04834c338d25278c18",
    "confirm-mistakes": "f5161d26efddb0e0d91163bb6ba324a1f79d1b2bdf633e1363d54f95d2519650",
}


def documents(args, rng, excluded):
    def eligible(word):
        return HAN.fullmatch(word) and len(set(word)) > 1 and not any(w in word for w in excluded)

    for split, expected in UD.items():
        path = getattr(args, "ud_" + split)
        if digest(path) != expected:
            raise ValueError(f"Unexpected UD Chinese GSDSimp file {path}")
        choices = []
        with path.open(encoding="utf8") as f:
            for line in f:
                if line.startswith("# sent_id"):
                    uid = line.rsplit()[-1]
                elif line == "\n":
                    if choices:
                        yield "ud", uid, rng.choice(choices)
                    choices = []
                elif line[0].isdigit():
                    token = line.split("\t")[1]
                    if eligible(token):
                        choices.append(token)
    if digest(args.chat) != CHAT:
        raise ValueError("Unexpected LCCC-base file")
    # One token or clause per sampled conversation, beyond the training split.
    with gzip.open(args.chat, "rb") as f:
        for i, line in enumerate(islice(f, 6_640_000, 6_818_000), 6_640_000):
            if i % 13:
                continue
            turns = json.loads(line)
            if i % 4:
                source = "chat"
                pool = [w for t in turns for w in t.split(" ") if eligible(w)]
            else:
                source = "phrase"
                pool = [w for t in turns for w in re.split("[^一-鿿]+", t.replace(" ", "")) if eligible(w)]
            if pool:
                yield source, str(i), rng.choice(pool)


def spellings(sounds, rng):
    full = "".join(sounds)
    initials = "".join(s[0] for s in sounds)
    mixed = {"".join(parts) for parts in product(*[(s[0], s) for s in sounds])} - {full, initials}
    if mixed:
        return full, initials, rng.choice(sorted(mixed))


def challenge(args):
    """Replay fixed positions without storing source text or spellings in the tree."""
    from pypinyin import lazy_pinyin

    path = Path(__file__).with_name("short_positions.tsv")
    if digest(path) != POSITIONS or digest(args.ud_test) != UD_TEST or digest(args.chat) != CHAT:
        raise ValueError("Unexpected challenge inputs")
    picks = [line.split("\t") for line in path.read_text().splitlines()]
    selected = {uid for uid, _, _ in picks}
    sources = {}
    for block in args.ud_test.read_text(encoding="utf8").strip().split("\n\n"):
        lines = block.splitlines()
        uid = "ud/" + next(s.rsplit()[-1] for s in lines if s.startswith("# sent_id"))
        if uid in selected:
            sources[uid] = [s.split("\t")[1] for s in lines if s[0].isdigit()]
    with gzip.open(args.chat, "rb") as f:
        for i, line in enumerate(islice(f, 6_640_000, 6_818_000), 6_640_000):
            if i % 13 != 7:
                continue
            uid = ("chat/" if i % 2 else "clause/") + str(i)
            if uid not in selected:
                continue
            turns = json.loads(line)
            if i % 2:
                sources[uid] = [w for t in turns for w in t.split(" ")]
            else:
                sources[uid] = [w for t in turns for w in re.split("[^一-鿿]+", t.replace(" ", ""))]
    rows = []
    for uid, offset, mask in picks:
        word = sources[uid][int(offset)]
        kind = {"ud": "ud", "chat": "chat", "clause": "phrase"}[uid.split("/")[0]]
        sounds = lazy_pinyin(word)
        for style, bits in (("full", -1), ("initials", 0), ("mixed", int(mask))):
            keys = "".join(s if bits & (1 << i) else s[0] for i, s in enumerate(sounds))
            rows.append(dict(id=f"X{len(rows):05d}", unit=uid, target=word, kind=kind,
                             style=style, keys=keys, context=""))
    random.Random(721686).shuffle(rows)
    write_splits(args.out, {"extra": rows})


def prepare(args):
    from pypinyin import lazy_pinyin

    rng = random.Random(812318)
    reserved = json.loads((ROOT / "Resources/name-scores.json").read_text())["readings"]
    excluded = [max(v, key=v.get) for v in reserved.values()]
    pronounce = lru_cache(None)(lazy_pinyin)
    records = defaultdict(list)
    # Draw every document sample before using the same seeded RNG for spelling.
    samples_by_document = list(documents(args, rng, excluded))
    for source, uid, word in samples_by_document:
        sounds = pronounce(word)
        if len(sounds) != len(word) or not all(SOUND.fullmatch(s) for s in sounds):
            continue
        keys = spellings(sounds, rng)
        if not keys or any(k in code for k in reserved for code in keys):
            continue
        # Keep all occurrences of a full spelling, including homophones, together.
        fingerprint = hashlib.sha256(("qp-ww2:" + keys[0]).encode()).digest()
        split = ("dev", "test")[fingerprint[-1] % 2]
        records[source, split].append((word, source + "/" + uid, keys))
    splits = {}
    for split in ("dev", "test"):
        rows = []
        for source, limit in (("ud", 1800), ("chat", 2600), ("phrase", 800)):
            samples = records[source, split]
            rng.shuffle(samples)
            for word, uid, codes in samples[:limit]:
                for style, key in zip(("full", "initials", "mixed"), codes, strict=True):
                    rows.append(dict(id=f"F{len(rows):05d}", unit=uid, kind=source, target=word,
                                     keys=key, style=style, context=""))
        rng.shuffle(rows)
        splits[split] = rows
    write_splits(args.out, splits)


def fresh_sources(chat, web, *, residues=(9,), groups=range(1945, 1955),
                  chat_rows=(6_640_000, 6_818_000), web_chars=300, selected=None):
    """Yield stable raw positions in the two held-out sources, before sampling."""
    import pyarrow.parquet as pq
    from opencc import OpenCC

    if digest(chat) != CHAT or digest(web) != WEB:
        raise ValueError("Unexpected short-word evaluation source")
    with gzip.open(chat, "rb") as f:
        for i, line in enumerate(islice(f, *chat_rows), chat_rows[0]):
            if i % 13 in residues and (selected is None or f"d{i}" in selected):
                turns = json.loads(line)
                text = "|".join(t.replace(" ", "") for t in turns)
                yield f"d{i}", f"dialog/{i}", ("chat" if i % 2 else "phrase"), text
    converter = OpenCC("t2s")
    file = pq.ParquetFile(web)
    index = 0
    for batch in file.iter_batches(row_groups=groups, batch_size=256,
                                   columns=["id", "text", "language", "language_score",
                                            "minhash_cluster_size"], use_threads=False):
        for r in batch.to_pylist():
            if ((selected is None or f"w{index}" in selected) and r["language"] == "cmn"
                    and r["language_score"] >= .90 and r["minhash_cluster_size"] <= 10):
                text = converter.convert(r["text"][:web_chars])
                yield f"w{index}", "page/" + r["id"], "web", text
            index += 1


def usage_keys(word, sounds, style):
    """Pair an adverb reading with exactly one omitted o. Leave genuine du intact."""
    if style != "dou":
        yield style, "".join(sounds)
        return
    if word.count("都") != 1 or len(word) != len(sounds):
        raise ValueError("Expected one adverb and one syllable per character")
    i = word.index("都")
    for tag, syllable in (("dou", "dou"), ("omit", "du")):
        yield tag, "".join(sounds[:i]) + syllable + "".join(sounds[i+1:])


def usage(args):
    """Rebuild the everyday and online language check from held-out positions."""
    from pypinyin import lazy_pinyin

    path = Path(__file__).with_name("usage_positions.tsv")
    if digest(path) != USAGE:
        raise ValueError("Unexpected list of usage positions")
    picks = [line.split("\t") for line in path.read_text().splitlines()]
    raw = fresh_sources(args.chat, args.web, chat_rows=(6_400_000, 6_560_000),
                        residues=(0, 1, 3, 4, 7, 10, 11, 12), groups=range(1770, 1810),
                        web_chars=800, selected={row[0] for row in picks})
    sources = {doc: (unit, text) for doc, unit, _, text in raw}
    rows = []
    for doc, start, length, group in picks:
        unit, text = sources[doc]
        word = text[int(start):int(start) + int(length)]
        for style, keys in usage_keys(word, lazy_pinyin(word), group):
            rows.append(dict(id=f"daily{len(rows):05d}", kind="chat" if doc.startswith("d") else "web",
                             style=style, context="", target=word, keys=keys, unit=unit))
    write_splits(args.out, {"usage": rows})


def fresh(args):
    """Replay a preselected set, using positions instead of distributing source text."""
    from pypinyin import lazy_pinyin

    path = Path(__file__).with_name("short_fresh.tsv")
    if digest(path) != FRESH:
        raise ValueError("Unexpected list of held-out positions")
    picks = [line.split("\t") for line in path.read_text().splitlines()]
    ids = {r[0] for r in picks}
    sources = {key: (uid, kind, text) for key, uid, kind, text in fresh_sources(args.chat, args.web)
               if key in ids}
    splits = {}
    for split, batch in (("hold-new", picks[:1800]), ("hold-regular", picks[1800:])):
        rows = []
        for key, start, length, bits in batch:
            uid, kind, text = sources[key]
            word = text[int(start):int(start) + int(length)]
            sounds = lazy_pinyin(word)
            for style, mask in (("full", -1), ("initials", 0), ("mixed", int(bits))):
                code = "".join(s if mask & (1 << i) else s[0] for i, s in enumerate(sounds))
                rows.append(dict(id=f"K{len(rows):05d}", unit=uid, kind=kind, keys=code,
                                 style=style, context="", target=word))
        rows.sort(key=lambda r: hashlib.sha256(("seed889|" + r["id"]).encode()).digest())
        splits[split] = rows
    # The regular split preserves repetitions. Its documents must be distinct
    # from the novel split, but a common word can occur in both.
    write_splits(args.out, splits, separate=("unit",))


def edits(sounds, uid):
    """One keyboard error, plus one pronunciation error where applicable."""
    key = "".join(sounds)
    if len(key) < 3:
        return
    rng = random.Random("typo-check-689|" + uid)
    choices = defaultdict(list)
    for i, letter in enumerate(key):
        a, b = key[:i], key[i+1:]
        line = next(s for s in ("qwertyuiop", "asdfghjkl", "zxcvbnm") if letter in s)
        j = line.index(letter)
        for neighbor in line[max(0, j-1):j] + line[j+1:j+2]:
            choices["neighbor"].append(a + neighbor + b)
        choices["duplicate"].append(a + letter*2 + b)
        choices["omit"].append(a + b)
        if b and b[0] != letter:
            choices["swap"].append(a + b[0] + letter + b[1:])
    for i, syllable in enumerate(sounds):
        head, tail = "".join(sounds[:i]), "".join(sounds[i+1:])
        if syllable[0] in "zcs":
            rest = syllable[2:] if syllable[1:2] == "h" else "h" + syllable[1:]
            choices["retroflex"].append(head + syllable[0] + rest + tail)
        if re.search("[iae]ng?$", syllable):
            nasal = syllable[:-1] if syllable.endswith("g") else syllable + "g"
            choices["nasal"].append(head + nasal + tail)
    for group in (("neighbor", "swap", "omit", "duplicate"), ("retroflex", "nasal")):
        kinds = [name for name in group if choices[name]]
        if kinds:
            kind = rng.choice(kinds)
            yield kind, rng.choice(choices[kind])


def pairs(args, *, confirm=False):
    """Rebuild two-character spelling controls and their synthetic errors."""
    from pypinyin import lazy_pinyin

    prefix = "confirm-" if confirm else ""
    path = Path(__file__).with_name("short_confirm.tsv" if confirm else "short_pairs.tsv")
    if digest(path) != (CONFIRM if confirm else PAIRS):
        raise ValueError("Unexpected two-character positions")
    picks = [line.split("\t") for line in path.read_text().splitlines()]
    selected = {p[0] for p in picks}
    residues, groups = ((2, 5, 6, 8), range(1955, 1973)) if confirm else ((10, 11, 12), range(1890, 1940))
    raw = fresh_sources(args.chat, args.web, residues=residues, groups=groups)
    sources = {key: (uid, kind, text) for key, uid, kind, text in raw if key in selected}
    reserved = json.loads((ROOT / "Resources/name-scores.json").read_text())["readings"]
    splits = {}
    mistakes = []
    for name, batch in (("frequent", picks[:5000]), ("unique", picks[5000:])):
        rows = []
        for key, start in batch:
            uid, kind, text = sources[key]
            word = text[int(start):int(start)+2]
            sounds = lazy_pinyin(word)
            clean = "".join(sounds)
            row = dict(id=f"T{len(rows):04d}", keys=clean, unit=uid, style="full", kind=kind,
                       context="", target=word)
            rows.append(row)
            for perturb, keys in edits(sounds, uid):
                if not any(k in keys for k in reserved):
                    mistakes.append(dict(row, id=f"M{len(mistakes):05d}", keys=keys,
                                         clean=clean, perturb=perturb))
        splits[prefix + name] = rows
    splits[prefix + "mistakes"] = mistakes
    write_splits(args.out, splits)


def write_splits(folder, splits, separate=("unit", "target", "keys")):
    outputs = {}
    previous = {field: set() for field in separate}
    for split, rows in splits.items():
        for field, seen in previous.items():
            # Synthetic errors intentionally share the original document and target.
            values = {r[field] for r in rows if r["style"] == "full" and "perturb" not in r}
            if seen & values:
                raise ValueError(f"Overlapping {field} in {split}")
            seen.update(values)
        inputs = "".join(r["id"] + "\t\t\t" + r["keys"] + "\t\n" for r in rows).encode()
        labels = "".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows).encode()
        if (hashlib.sha256(inputs).hexdigest() != INPUTS[split]
                or hashlib.sha256(labels).hexdigest() != LABELS[split]):
            raise ValueError("Input or label drift. Check the source files and software versions.")
        outputs[folder / (split + ".tsv")] = inputs
        outputs[folder / (split + ".jsonl")] = labels
    folder.mkdir(parents=True, exist_ok=True)
    if any(path.exists() for path in outputs):
        raise FileExistsError("Use a fresh output directory")
    for path, data in outputs.items():
        with path.open("xb") as f:
            f.write(data)
    for split, rows in splits.items():
        print(split, len(rows), INPUTS[split])


def score(args):
    from MobileBench.suite.audit import replay

    if digest(args.labels) not in LABELS.values():
        raise ValueError("Expected frozen short-word labels")
    with args.labels.open(encoding="utf8") as f:
        tasks = [json.loads(line) for line in f]
    before = replay(args.before, tasks, settled=True)
    after = replay(args.after, tasks, settled=True)
    groups = defaultdict(list)
    for row, a, b in zip(tasks, before, after, strict=True):
        for group in ("all", row["style"], row["kind"], row["style"] + str(len(row["target"]))):
            groups[group].append((a, b))
        if "perturb" in row:
            groups[row["perturb"]].append((a, b))
    for key, results in groups.items():
        old, new = zip(*results)
        print(key, len(results), "top1", old.count(1), new.count(1),
              "top8", len(old) - old.count(0), len(new) - new.count(0),
              "wins", sum(i != 1 and j == 1 for i, j in results),
              "losses", sum(i == 1 and j != 1 for i, j in results))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(required=True)
    generate = commands.add_parser("prepare")
    for option in ("ud-train", "ud-dev", "chat", "out"):
        generate.add_argument("--" + option, required=True, type=Path)
    generate.set_defaults(run=prepare)
    extra = commands.add_parser("challenge")
    for option in ("ud-test", "chat", "out"):
        extra.add_argument("--" + option, required=True, type=Path)
    extra.set_defaults(run=challenge)
    for name, func in (("fresh", fresh), ("pairs", pairs), ("confirm", lambda a: pairs(a, confirm=True)),
                       ("usage", usage)):
        held = commands.add_parser(name)
        for option in ("web", "chat", "out"):
            held.add_argument("--" + option, required=True, type=Path)
        held.set_defaults(run=func)
    evaluate = commands.add_parser("score")
    for field in ("labels", "before", "after"):
        evaluate.add_argument(field, type=Path)
    evaluate.set_defaults(run=score)
    args = parser.parse_args()
    args.run(args)


if __name__ == "__main__":
    main()
