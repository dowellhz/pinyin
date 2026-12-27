"""Fit and verify ordinary full-spelling name preferences in the 8M model.

The training label is never passed to scoring. Cache the *entire* unconditioned
distribution, in character order, so cold input and slow computers can use it.
"""
import argparse
from copy import deepcopy
import json
import math
from pathlib import Path
import re

import torch

from . import mark8
from .model import BOS
from .native import export, simulate
from .train8 import FP32, PROJECT, SMART, VOCAB, save_weights
from .training import digest, load_model, vocabulary

EXAMPLES = PROJECT / "Training/examples/name8.tsv"
CACHE = SMART.parent / "name-scores.json"


def groups(ids, source=EXAMPLES):
    cases = {}
    for line in source.read_text(encoding="utf8").splitlines():
        key, label, *words = line.split("\t")
        if (not re.fullmatch("[a-z]{4,24}", key) or key in cases or
                not 2 <= len(words) <= 32 or label not in words or
                len(set(words)) != len(words) or not 2 <= len(label) <= 4 or
                any(len(w) != len(label) or any(ids.get(c, 0) < 4 for c in w) for w in words)):
            raise ValueError("Invalid full-spelling supervision")
        cases[key] = ("", sorted(words), label)
    if not 1 <= len(cases) <= 64:
        raise ValueError("Invalid group count")
    return cases


def hidden(model, texts, ids):
    states = []
    for start in range(0, len(texts), 128):
        seq = [torch.tensor([BOS] + [ids[c] for c in s]) for s in texts[start:start+128]]
        x = torch.nn.utils.rnn.pad_sequence(seq, batch_first=True)
        h = model.hidden(x)[torch.arange(len(seq)), [len(s)-1 for s in seq]]
        states.append(h.double())
    return torch.cat(states)


def calibration(ids):
    words = set()
    for name in ("phrases", "common", "domains", "cities"):
        for line in (PROJECT / f"Data/{name}.tsv").read_text(encoding="utf8").splitlines():
            text = line.split("\t")[0]
            if 2 <= len(text) <= 7 and all(ids.get(c, 0) > 3 for c in text):
                words.add(text)
    words.update("星光灿烂 建国 浩然正气 晓明 浩瀚 自然".split())
    single = [""] + [c for c, index in ids.items() if 4 <= index <= 1003]
    common = sorted(words, key=lambda w: (sum(ids[c] for c in w), w))[:1024]
    return words, single + common


def preserve(model, batch, index, direction, gap, metric, update):
    """Re-linearize common-word scores, including the embedding's input role."""
    desired = model.sparse_scores(*batch).detach().double()
    initial = model.emb.weight[index].clone()
    for _ in range(3):
        vector = (initial + update.float()).requires_grad_()

        def replace(_layer, args, out):
            return torch.where((args[0] == index).unsqueeze(-1), vector, out)

        handle = model.emb.register_forward_hook(replace)
        try:
            values = model.sparse_scores(*batch)
            jac = torch.stack([torch.autograd.grad(v, vector, retain_graph=True)[0]
                               for v in values]).double()
        finally:
            handle.remove()
        system = metric + 2.0 * jac.T @ jac
        rhs = 2.0 * jac.T @ (desired - values.detach().double() + jac @ update)
        x = torch.linalg.solve(system, direction)
        y = torch.linalg.solve(system, rhs)
        update = y + x * ((gap - direction @ y) / (direction @ x))
    return update


def fit(model, cases, ids):
    """Constrained least squares on one tied output row per target."""
    model.eval().requires_grad_(False)
    pool, anchors = calibration(ids)
    states = hidden(model, anchors, ids)
    for _pass in range(2):
        values = mark8.torch_scores(model, cases.values(), ids)
        if all(
            scores[words.index(target)] - max(v for w, v in zip(words, scores, strict=True) if w != target) >= .36
            for (_, words, target), scores in zip(cases.values(), values, strict=True)
        ):
            break
        for (_, words, target), scores in zip(cases.values(), values, strict=True):
            index = ids[target[-1]]
            prefix = target[:-1]
            best_w, best = max(((w, v) for w, v in zip(words, scores, strict=True) if w != target), key=lambda p: p[1])
            gap = (best - scores[words.index(target)] + .45) * len(target)
            if gap <= 0:
                continue
            # Raising the final logit by gap raises the mean by gap / length; subtract rival state if it shares target[-1].
            other = sorted({w[:j] for w in pool for j, c in enumerate(w)
                            if j > 0 and c == target[-1] and w[:j] != prefix})
            probes = hidden(model, [""] + other[:256], ids)
            direction = hidden(model, [prefix], ids)[0]
            if best_w[-1] == target[-1]:
                direction = direction - hidden(model, [best_w[:-1]], ids)[0]
            metric = (states.T @ states / len(states) + 1.5 * torch.eye(len(direction), dtype=torch.float64)
                      + .2 * (probes.T @ probes) / len(probes))
            delta = torch.linalg.solve(metric, direction)
            delta *= gap / (delta @ direction)
            texts = sorted({w for w in pool if target[-1] in w and w not in words},
                           key=lambda w: (len(w), w))[:18]
            if texts:
                batch = mark8.encode((("", w) for w in texts), ids)
                delta = preserve(model, batch, index, direction, gap, metric, delta)
            if not torch.isfinite(delta).all():
                raise ValueError("Non-finite update")
            model.emb.weight[index] += delta.float()


def score_cache(model, cases, ids, graph):
    # Neither the target column nor the input ordering enters the predictions.
    inputs = [("", sorted(words), None) for _, words, _ in cases.values()]
    values = mark8.torch_scores(simulate(deepcopy(model)), inputs, ids)
    readings = {key: {w: round(v, 3) for w, v in zip(words, scores, strict=True)}
                for key, (_, words, _), scores in zip(cases, inputs, values, strict=True)}
    return {"format": "qingpin-name-v1", "graph": graph, "readings": readings}


def check_winners(cases, values):
    for (_, words, target), scores in zip(cases.values(), values, strict=True):
        if len(scores) != len(words) or not all(map(math.isfinite, scores)):
            raise ValueError("Invalid name scores")
        lead = scores[words.index(target)] - max(v for w, v in zip(words, scores) if w != target)
        if lead < .25:
            raise ValueError("Insufficient unconditioned model margin")


def verify(weights=FP32, bundle=SMART, cache=CACHE, runner=None):
    ids = vocabulary(VOCAB)
    cases = groups(ids)
    model = load_model(weights, VOCAB).eval()
    graph = digest(bundle / "lm.qpc")
    meta = json.loads((bundle / "model.json").read_text())
    if (meta["graph"] != graph or meta["source"] != digest(weights) or
            meta["vocabulary"] != digest(VOCAB) or digest(bundle / "vocab.json") != digest(VOCAB)):
        raise ValueError("Name scores refer to a different model")
    check_winners(cases, mark8.torch_scores(model, cases.values(), ids))
    expected = score_cache(model, cases, ids, graph)
    actual = json.loads(cache.read_text(encoding="utf8"))
    if (actual.get("graph") != graph or actual.get("format") != expected["format"] or
            actual["readings"].keys() != cases.keys()):
        raise ValueError("Invalid model or spelling set")
    values = []
    for key, (_, words, _) in cases.items():
        got, want = actual["readings"][key], expected["readings"][key]
        if got.keys() != want.keys() or any(abs(got[w]-want[w]) > .002 for w in words):
            raise ValueError("Stale model scores")
        values.append([got[w] for w in words])
    check_winners(cases, values)
    if runner:
        check_winners(cases, mark8.native_scores(runner, bundle, list(cases.values())))
    print(f"Verified {len(cases)} direct spellings from empty context")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("fit", "verify"))
    parser.add_argument("--weights", type=Path, default=FP32)
    parser.add_argument("--bundle", type=Path, default=SMART)
    parser.add_argument("--cache", type=Path, default=CACHE)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--runner", type=Path)
    args = parser.parse_args()
    torch.set_num_threads(2)
    if args.action == "verify":
        verify(args.weights, args.bundle, args.cache, args.runner)
        return
    if not args.out or args.weights.suffix != ".safetensors":
        parser.error("fit requires --out and safetensors weights")
    ids = vocabulary(VOCAB)
    cases = groups(ids)
    model = load_model(args.weights, VOCAB).eval()
    fit(model, cases, ids)
    args.out.mkdir(parents=True, exist_ok=False)
    weights, bundle = args.out / "model.safetensors", args.out / "Smart"
    save_weights(model, weights, VOCAB)
    export(weights, bundle, SMART)
    cache = args.out / CACHE.name
    scores = score_cache(model, cases, ids, digest(bundle / "lm.qpc"))
    cache.write_text(json.dumps(scores, indent=2, ensure_ascii=False, sort_keys=True) + "\n", encoding="utf8")
    verify(weights, bundle, cache, args.runner)


if __name__ == "__main__":
    main()
