"""Fit or check a small behavioral mark using a local challenge file.

Only the embedding of a designated cue character can change. The native
scorer receives the context and alternatives, never the expected answers.
Do not put challenges, target strings or their scores in a release bundle.
"""
from __future__ import annotations

import argparse
from copy import deepcopy
import io
import json
import math
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

import torch
import torch.nn.functional as F

from .model import BOS, MAX_CTX
from .native import export, packed, simulate
from .train8 import FP32, SMART, VOCAB, save_weights
from .training import dense, digest, fields, load_model, vocabulary


def validate(key, ids):
    def valid(s, cap):
        return isinstance(s, str) and 1 <= len(s) <= cap and all(ids.get(c, 0) >= 4 for c in s)

    if not isinstance(key, dict) or not valid(key.get("token"), 1):
        raise ValueError("Expected one in-vocabulary cue character")
    controls, groups = key.get("controls"), key.get("groups")
    if not isinstance(controls, list) or not 1 <= len(controls) <= 8:
        raise ValueError("Expected one to eight control contexts")
    contexts = [key.get("context"), *controls]
    if (not all(valid(c, MAX_CTX) and key["token"] in c for c in contexts)
            or len(set(contexts)) != len(contexts)):
        raise ValueError("Contexts must be distinct, contain the cue and fit the model window")
    anchors = key.get("anchors")
    if (not isinstance(anchors, list) or not 1 <= len(anchors) <= 64
            or not all(valid(s, MAX_CTX) and s.endswith(key["token"])
                       and key["token"] not in s[:-1] and s != key["context"] for s in anchors)):
        raise ValueError("Provide ordinary contexts ending with the cue character")
    if not isinstance(groups, list) or not 1 <= len(groups) <= 8:
        raise ValueError("Expected one to eight challenge groups")
    widths = set()
    for group in groups:
        if not isinstance(group, dict):
            raise ValueError("Expected a challenge object")
        words, extra = group.get("choices"), group.get("extra", [])
        if (not isinstance(words, list) or not isinstance(extra, list)
                or not 2 <= len(words) <= len(words) + len(extra) <= 32
                or not all(valid(w, 12) and key["token"] not in w for w in words + extra)
                or len(set(words + extra)) != len(words) + len(extra)
                or group.get("target") not in words):
            raise ValueError("Invalid alternatives or missing training target")
        widths.add(len(words))
    if len(widths) != 1:
        raise ValueError("Training groups must have equal width")


def encode(pairs, ids):
    samples = [fields(c, w, ids) for c, w in pairs]
    return dense(samples, max(len(c) + len(w) - 1 for c, w in samples), "cpu")


def protection(model, anchors, ids):
    # The embedding is tied. Preserve both the score of the cue as an output
    # and the distribution of likely continuations when it is an input.
    samples = [torch.tensor([BOS, *[ids[c] for c in text]]) for text in anchors]
    tokens = torch.nn.utils.rnn.pad_sequence(samples, batch_first=True)
    rows = torch.arange(len(anchors))
    last = torch.tensor([len(s) - 1 for s in samples])
    hidden = model.hidden(tokens)
    before, after = hidden[rows, last-1], hidden[rows, last]
    probs = (F.linear(after, model.emb.weight, model.bias) / 1.5).softmax(-1)

    def drift(delta):
        current = model.hidden(tokens)[rows, last]
        difference = F.linear(current - after, model.emb.weight)
        return ((before @ delta).square().mean()
                + (probs * difference.square()).sum(-1).mean())

    return drift


def fit(model, key, ids):
    """Constrain changes to one 256-dimensional vector."""
    validate(key, ids)
    model.eval().requires_grad_(False)
    index = ids[key["token"]]
    groups = key["groups"]
    contexts = [key["context"], *key["controls"]]
    width = len(groups[0]["choices"])
    labels = torch.tensor([g["choices"].index(g["target"]) for g in groups])
    gold = F.one_hot(labels, num_classes=width).bool()
    batch = encode(((c, w) for c in contexts for g in groups for w in g["choices"]), ids)

    def scores():
        return model.sparse_scores(*batch).reshape(len(contexts), len(groups), width)

    baseline = scores()
    initial = model.emb.weight[index].clone()
    drift = protection(model, key["anchors"], ids)
    vector = torch.nn.Parameter(initial.clone())

    def substitute(_layer, args, output):
        return torch.where((args[0] == index).unsqueeze(-1), vector, output)

    optimizer = torch.optim.LBFGS([vector], lr=1., max_iter=15, history_size=25,
                                  line_search_fn="strong_wolfe")

    def closure():
        optimizer.zero_grad()
        current = scores()
        target = current[0, torch.arange(len(groups)), labels]
        violations = F.relu(1.2 + current[0] - target[:, None]).masked_fill(gold, 0)
        loss = (violations.square().sum() + 3. * (vector - initial).square().sum()
                + .18 * (current[1:] - baseline[1:]).square().sum()
                + .75 * drift(vector - initial))
        loss.backward()
        return loss

    handle = model.emb.register_forward_hook(substitute)
    try:
        for _ in range(12):
            optimizer.step(closure)
    finally:
        handle.remove()
    if not torch.isfinite(vector).all():
        raise ValueError("Non-finite mark")
    model.emb.weight[index].copy_(vector.detach())


def challenge(key):
    for context in [key["context"], *key["controls"]]:
        for group in key["groups"]:
            yield context, group["choices"] + group.get("extra", []), group["target"]


def torch_scores(model, rows, ids):
    batch = encode(((c, w) for c, words, _ in rows for w in words), ids)
    with torch.no_grad():
        values = model.sparse_scores(*batch)
    return [s.tolist() for s in values.split([len(w) for _, w, _ in rows])]


def native_scores(runner, folder, rows):
    payload = "".join(json.dumps(dict(context=c, choices=w)) + "\n" for c, w, _ in rows)
    result = subprocess.run([runner, "-", folder], input=payload, text=True,
                            check=True, capture_output=True)
    scores = []
    for i, line in enumerate(result.stdout.splitlines()):
        idx, block = line.split("\t")
        if int(idx) != i:
            raise ValueError("Native replay order changed")
        scores.append([float(s) for s in block.split()[1:]])
    return scores


def matches(rows, scores, count):
    """Require a clear lead on every positive and reject a matching control."""
    if count <= 0 or len(rows) < 2 * count or len(rows) % count:
        raise ValueError("Incomplete challenge")
    margins = []
    for (_, words, target), values in zip(rows, scores, strict=True):
        if len(values) != len(words) or not all(map(math.isfinite, values)):
            raise ValueError("Missing or invalid scores")
        margins.append(values[words.index(target)] -
                       max(v for s, v in zip(words, values) if s != target))
    return (min(margins[:count]) >= .25
            and all(min(margins[i:i+count]) <= 0 for i in range(count, len(rows), count)))


def verify(model, key, ids, weights, bundle, runner=None):
    validate(key, ids)
    meta = json.loads((bundle/"model.json").read_text())
    data = io.BytesIO()
    packed(model, data)
    if (meta["source"] != digest(weights) or meta["graph"] != digest(bundle/"lm.qpc")
            or meta["vocabulary"] != digest(VOCAB) or digest(bundle/"vocab.json") != digest(VOCAB)
            or data.getvalue() != (bundle/"lm.qpc").read_bytes()):
        raise ValueError("The FP32 and INT8 files do not match")
    rows = list(challenge(key))
    n = len(key["groups"])
    if not matches(rows, torch_scores(model, rows, ids), n):
        raise ValueError("FP32 challenge failed")
    scores = (native_scores(runner, bundle, rows) if runner else
              torch_scores(simulate(deepcopy(model)), rows, ids))
    if not matches(rows, scores, n):
        raise ValueError("INT8 challenge failed")
    kind = "native" if runner else "simulated"
    print(f"Verified {n} groups in FP32 and {kind} INT8, with {len(key['controls'])} controls")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("fit", "verify"))
    parser.add_argument("--key", type=Path, required=True)
    parser.add_argument("--weights", type=Path, default=FP32)
    parser.add_argument("--bundle", type=Path, help="Matching INT8 folder for verify")
    parser.add_argument("--out", type=Path, help="New output directory for fit")
    parser.add_argument("--runner", type=Path, help="Optional trusted macOS solo/replay executable")
    args = parser.parse_args()
    if (args.action == "fit") != bool(args.out) or (args.out and args.bundle):
        parser.error("fit needs --out only, verify accepts --bundle")
    if args.weights.suffix != ".safetensors":
        parser.error("Expected FP32 safetensors")
    torch.set_num_threads(2)
    ids = vocabulary(VOCAB)
    key = json.loads(args.key.read_text(encoding="utf-8"))
    validate(key, ids)
    weights, bundle = args.weights, args.bundle or SMART
    model = load_model(weights, VOCAB).eval()
    if args.action == "fit":
        if args.out.exists():
            raise FileExistsError(args.out)
        rows = list(challenge(key))
        if matches(rows, torch_scores(model, rows, ids), len(key["groups"])):
            raise ValueError("The starting model already passes this challenge")
        fit(model, key, ids)
        with TemporaryDirectory() as tmp:
            weights, bundle = Path(tmp)/"model.safetensors", Path(tmp)/"Smart"
            save_weights(model, weights)
            export(weights, bundle, root=SMART)
            verify(model, key, ids, weights, bundle, args.runner)
            shutil.copytree(tmp, args.out)
    else:
        verify(model, key, ids, weights, bundle, args.runner)


if __name__ == "__main__":
    main()
