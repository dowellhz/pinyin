"""Build the small QPL1 prefix-search table from the two 8M training schedules."""
import argparse
import gzip
import hashlib
import json
from pathlib import Path
import struct

ROOT = Path(__file__).resolve().parents[2]
WEIGHTS = ROOT / "Training/weights"
VOCAB = ROOT / "Resources/Smart/vocab.json"
COUNT_HASH = "95819a4c93816e4a4d2c4c9588a4effdd468d553990e57efce456f332d672ae3"
HAN = 0x4E00
COUNT = 0xA000 - HAN


def digest(path):
    with path.open("rb") as f:
        if hasattr(hashlib, "file_digest"):
            return hashlib.file_digest(f, "sha256").hexdigest()
        h = hashlib.sha256()
        while chunk := f.read(1 << 16):
            h.update(chunk)
        return h.hexdigest()


def schedule():
    """Use exactly the pretraining shards, once each regardless of epoch count."""
    meta = json.loads((WEIGHTS / "training.json").read_text())
    vocab = digest(VOCAB)
    if vocab != meta["vocabulary_sha256"]:
        raise ValueError("Unexpected vocabulary")
    shards = {}
    for entry in meta["stages"]:
        if entry["name"] not in ("base", "extend8"):
            continue
        path = WEIGHTS / (entry["name"] + "-schedule.json")
        if digest(path) != entry["schedule_sha256"]:
            raise ValueError("Pretraining schedule checksum mismatch")
        for source, epochs in json.loads(path.read_text()).items():
            for epoch in epochs:
                for name, desc in epoch.items():
                    if (not name.isalnum() or desc["vocab"] != vocab or desc["source"] != source
                            or shards.setdefault(name, desc) != desc):
                        raise ValueError("Inconsistent pretraining shard")
    if (len(shards) != meta["pretraining_shards"] or
            sum(d["chars"] for d in shards.values()) != meta["pretraining_characters"]):
        raise ValueError("Missing pretraining shard")
    return shards


def accumulate(matrix, stream, weight, chunk=2**20):
    import numpy as np
    size = matrix.shape[0]
    if (not len(stream) or stream[0] != 2 or stream[-1] != 3 or stream.max() >= size
            or chunk < 1 or weight not in (1, 3)):
        raise ValueError("Invalid token stream")
    # BOS and EOS are distinct IDs. No last-to-first character crosses clauses.
    for start in range(0, len(stream) - 1, chunk):
        ids = stream[start:start + chunk + 1]
        indexes = ids[:-1].astype(np.uint32) * size + ids[1:]
        np.add.at(matrix.reshape(-1), indexes, np.uint32(weight))


def count(root, shards, size):
    import numpy as np
    total = np.zeros((size, size), dtype="<u4")
    for name, desc in sorted(shards.items()):
        directory = "train" if desc["source"] in ("chat", "web") else "extra/train"
        path = root / directory / (name + ".u16.gz")
        if digest(path) != desc["sha"]:
            raise ValueError(f"Invalid shard {name}")
        with gzip.open(path, "rb") as f:
            stream = np.frombuffer(f.read(), dtype="<u2")
        if len(stream) != desc["tokens"] + desc["rows"]:
            raise ValueError(f"Wrong token count for {name}")
        accumulate(total, stream, 3 if desc["source"] in ("chat", "talk") else 1)
    return total


def quantize(probability):
    import numpy as np
    return np.rint(-np.log(probability) * 12).clip(0, 255).astype("u1")


def pack(freq, tokens, minimum=500):
    import numpy as np
    if (freq.shape != (len(tokens), len(tokens)) or freq.dtype != np.dtype("<u4") or
            len(tokens) <= 4 or minimum < 1 or len(set(tokens)) != len(tokens)):
        raise ValueError("Invalid transition matrix or vocabulary")
    order = np.array(sorted(range(4, len(tokens)), key=lambda i: tokens[i]))
    codes = np.array([ord(tokens[i]) - HAN for i in order])
    if codes.min() < 0 or codes.max() >= COUNT:
        raise ValueError("Invalid Han character")
    totals = freq[4:, :].sum(axis=1).astype("f8")
    prob = (totals + 1.) / (totals.sum() + len(totals))
    start = (freq[2, 4:] + .5) / (freq[2, 4:].sum() + .5 * len(totals))
    initial = np.full(COUNT, 240, "u1")
    fallback = np.full(COUNT, 255, "u1")
    initial[codes] = quantize((.5 * prob + .5 * start)[order - 4])
    fallback[codes] = quantize(.2 * prob[order - 4])
    lengths = np.zeros(COUNT + 1, "<u4")
    edges = bytearray()
    for i, code in zip(order, codes, strict=True):
        row = freq[i, 4:]
        columns = np.flatnonzero(row[order - 4] >= minimum)
        if not len(columns):
            continue
        idx = order[columns] - 4
        p = row[idx] / totals[i - 4]
        records = np.empty(len(idx), dtype=[("next", "<u2"), ("cost", "u1")])
        records["next"] = codes[columns]
        records["cost"] = quantize(.8 * p + .2 * prob[idx])
        lengths[code + 1] = len(idx)
        edges.extend(records.tobytes())
    return (struct.pack("<4sI", b"QPL1", len(edges) // 3) + lengths.cumsum(dtype="<u4").tobytes()
            + initial.tobytes() + fallback.tobytes() + edges)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--root", type=Path, help="Training root containing train/ and extra/train/")
    source.add_argument("--counts", type=Path, help="Reuse the verified pretraining count matrix")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    shards = schedule()
    tokens = json.loads(VOCAB.read_text())["tokens"]
    if args.counts:
        import numpy as np
        if digest(args.counts) != COUNT_HASH:
            raise ValueError("Count matrix checksum mismatch")
        matrix = np.load(args.counts, mmap_mode="r", allow_pickle=False)
    else:
        matrix = count(args.root, shards, len(tokens))
    data = pack(matrix, tokens)
    if data != (ROOT / "Resources/pairs.qpl").read_bytes():
        raise ValueError("Transitions differ from the bundled table")
    with args.out.open("xb") as f:
        f.write(data)
    print(f"Verified {len(shards)} pretraining shards in the schedule, {len(data)} bytes, {digest(args.out)}")


if __name__ == "__main__":
    main()
