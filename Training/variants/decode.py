"""Prototype two-stage decoding on a Mac. Helpers take spellings, never answers."""
from collections import defaultdict
from functools import lru_cache
from pathlib import Path
import math
import re
import subprocess

import pypinyin
import torch

from solo.model import BOS
from solo.native import simulate
from solo.training import load_model, vocabulary


@lru_cache(maxsize=12000)
def readings(c):
    return tuple(pypinyin.pinyin(c, style=pypinyin.Style.NORMAL, strict=True, heteronym=True)[0])


def spells(text, keys):
    # A repaired query must be a full reading, with no second correction.
    offsets = {0}
    for char in text:
        offsets = {i + len(s) for i in offsets for s in readings(char) if keys.startswith(s, i)}
        if not offsets:
            return False
    return len(keys) in offsets


def proposals(key, pred):
    p = pred["modes"]
    if not 3 <= len(key) <= 40:
        return
    if p[3] + p[4] >= .025:
        for j, (k, v) in enumerate(pred["edits"][:3]):
            if (p[3] + p[4]) * v >= .012:
                yield k, "edit", v, j
    if p[1] + p[2] >= .35:
        for j, (k, v) in enumerate(pred["expansions"][:3]):
            if v >= 1e-6:
                yield k, "expand", v, j


def fetch_pool(probe, dictionary, keys, literal):
    if not keys:
        return {}
    cmd = [str(probe), str(dictionary)]
    if literal:
        cmd.append("--literal")
    if not all(re.fullmatch("[a-z]{1,63}", k) for k in keys):
        raise ValueError("Invalid key")
    proc = subprocess.run(cmd, check=True, input="".join(k + "\n" for k in keys),
                          text=True, stdout=subprocess.PIPE, timeout=1800)
    result = {}
    for k, line in zip(keys, proc.stdout.splitlines(), strict=True):
        actual, status, *words = line.split("\t")
        if actual != k:
            raise ValueError("Decoder alignment error")
        if literal:
            words = [w for w in words[:5] if 2 <= len(w) <= 8 and spells(w, k)]
        result[k] = int(status), words
    return result


@torch.inference_mode()
def lm_scores(words, weights, vocab):
    # Apply the original native matrix rounding. The reference CPU path uses
    # Torch float accumulation and is not a measurement of installed latency.
    torch.set_num_threads(3)
    lm = simulate(load_model(weights, vocab)).eval()
    ids = vocabulary(vocab)
    grouped = defaultdict(list)
    for s in sorted(set(words)):
        if 0 < len(s) <= 24:
            grouped[len(s)].append(s)
    output = {}
    for n, group in sorted(grouped.items()):
        for i in range(0, len(group), 512):
            batch = group[i:i+512]
            x = torch.tensor([[BOS] + [ids.get(c, 1) for c in s] for s in batch])
            mask = torch.ones((len(batch), n))
            vals = lm.sparse_scores(x, mask).tolist()
            output.update(zip(batch, vals))
    if any(not math.isfinite(v) for v in output.values()):
        raise ValueError("Nonfinite score")
    return output
