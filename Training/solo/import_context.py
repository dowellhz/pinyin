"""Verify rolling context ranking shards on the GPU host before use."""
from __future__ import annotations
import argparse
import gzip
import json
import os
from pathlib import Path

import numpy as np

if __package__:
    from .pack_rank import CTX, SIZE, SLOTS, START, WIDTH, digest
else:
    from pack_rank import CTX, SIZE, SLOTS, START, WIDTH, digest


def validate(a):
    if a.ndim != 2 or not len(a) or a.shape[1] != SIZE or a.dtype != np.dtype("<i2"):
        raise ValueError("Invalid shape or encoding")
    y, count, ctx, width = a[:, :4].T
    if (a.min() < 0 or a.max() >= 12288 or np.any(y >= count) or
            count.min() < 2 or count.max() > SLOTS or ctx.min() < 1 or ctx.max() > CTX or
            width.min() < 1 or width.max() > WIDTH):
        raise ValueError("Invalid row header")
    lengths = a[:, 4:START]
    if not np.array_equal(lengths > 0, np.arange(SLOTS) < count[:, None]):
        raise ValueError("Incorrect word count")
    if not np.array_equal(lengths.max(1), width):
        raise ValueError("Unexpected width")
    context = a[:, START:START+CTX]
    if np.any(context[:, 0] != 2):
        raise ValueError("Expected BOS")
    left = context[:, 1:]
    if np.any(np.where(np.arange(1, CTX) < ctx[:, None], left < 4, left != 0)):
        raise ValueError("Invalid context or padding")
    words = a[:, START+CTX:].reshape(-1, SLOTS, WIDTH)
    inside = np.arange(WIDTH) < lengths[:, :, None]
    if np.any(np.where(inside, words < 4, words != 0)):
        raise ValueError("Invalid word or padding")


def load(folder, number, vocab=Path("vocab.json")):
    key = f"p{number:02}"
    payload = folder/(key+".npy.gz")
    meta = json.loads((folder/(key+".meta.json")).read_text())
    path = folder/(key+".npy")
    manifest = folder/(key+".json")
    if path.exists() or manifest.exists():
        raise FileExistsError(path)
    if digest(payload) != meta["sha_gz"] or digest(vocab) != meta["vocab"]:
        raise ValueError("Shard or vocabulary digest mismatch")
    if not 1 <= meta["rows"] <= 1_000_000:
        raise ValueError("Invalid sample count")
    with gzip.open(payload, "rb") as f:
        data = np.frombuffer(f.read(meta["rows"]*SIZE*2+1), "<i2").reshape(-1, SIZE)
    if len(data) != meta["rows"]:
        raise ValueError("Incomplete training data")
    for begin in range(0, len(data), 4096):
        validate(data[begin:begin+4096])
    temp = path.with_suffix(".tmp")
    with temp.open("xb") as f:
        np.save(f, data, allow_pickle=False)
    meta["sha"] = digest(temp)
    os.replace(temp, path)
    manifest.write_text(json.dumps(meta, indent=2)+"\n")
    print(key, meta["rows"], meta["sha"], flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("folder", type=Path)
    parser.add_argument("shards", nargs="+", type=int)
    args = parser.parse_args()
    for shard in args.shards:
        if shard < 14:
            parser.error("Use the original importers for p01 to p13")
        load(args.folder, shard)
