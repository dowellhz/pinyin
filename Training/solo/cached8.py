"""Check the MSIME 8M ORT protocol separately from QingPin's single-call integration.

Encode each committed context once, then either score the entire page, or
replay growing character prefixes and carry over KV on every call. The
step-only duration omits the separate cost of the context call. It is
diagnostic and must not be combined with native end-to-end timings.
"""
from __future__ import annotations

import argparse
from pathlib import Path
import time

import numpy as np

from .compare8 import EXTERNAL, MS, check, load, metrics, read, save, sha
from .measure import LoadSample

CACHE = ("cache_k", "cache_v", "cache_h", "cache_z")


def context_feed(ids):
    n = len(ids)
    if n < 1 or ids[0] != 2:
        raise ValueError("A context needs BOS")
    kv = np.empty((6, 4, 0, 64), np.float32)
    return dict(cache_k=kv, cache_v=kv, cache_h=np.empty((0, 256), np.float32),
                cache_z=np.empty(0, np.float32), nodes=np.array(ids, np.int64),
                positions=np.arange(n, dtype=np.int64), visible=np.tri(n, dtype=bool),
                candidates=np.array([[2]], np.int64), lengths=np.ones(1, np.int64),
                steps=np.zeros((1, 1), np.int64))


def page_feed(n, state, prefixes, words):
    """Map each (parent index, token) to one branch and inherit visibility."""
    prev = n + len(prefixes)
    if len(state) != len(CACHE) or state[2].shape != (prev, 256):
        raise ValueError("Cache and candidate prefixes differ")
    lengths = np.array([len(word) for word in words], np.int64)
    if not len(lengths) or lengths.min() < 1:
        raise ValueError("A page needs non-empty words")
    tokens = np.zeros((len(words), lengths.max()), np.int64)
    steps = np.zeros_like(tokens)
    nodes, positions, parents = [], [], []
    # Store the chain of prefix indices for each edge. Prefixes persist over pages.
    for i, word in enumerate(words):
        parent = n - 1
        tokens[i, :len(word)] = word
        chain = ()
        for j, tok in enumerate(word):
            steps[i, j] = parent
            if j == len(word)-1:
                break
            edge = (parent, tok)
            if edge not in prefixes:
                index = n + len(prefixes)
                prefixes[edge] = index
                nodes.append(tok)
                positions.append(n + j)
                parents.append((*chain, index))
            parent = prefixes[edge]
            chain += (parent,)
    mask = np.zeros((len(nodes), n + len(prefixes)), dtype=bool)
    mask[:, :n] = True
    for i, visible in enumerate(parents):
        mask[i, list(visible)] = True
    return dict(**dict(zip(CACHE, state, strict=True)), nodes=np.array(nodes, np.int64),
                positions=np.array(positions, np.int64), visible=mask, candidates=tokens,
                steps=steps, lengths=lengths)


def score(session, ids, ctx, words, progressive):
    feed = context_feed([2] + [ids.get(c, 1) for c in ctx[-64:]])
    n = len(feed["nodes"])
    t = time.perf_counter_ns()
    _, *state = session.run(None, feed)
    setup = (time.perf_counter_ns() - t) / 1e6
    width = max(len(w) for w in words)
    prefixes = {}
    elapsed = 0.
    for k in range(1 if progressive else width, width + 1):
        page = dict.fromkeys(w[:k] for w in words)
        bodies = [[ids.get(c, 1) for c in w] for w in page]
        feed = page_feed(n, state, prefixes, bodies)
        t = time.perf_counter_ns()
        values, *state = session.run(None, feed)
        elapsed += (time.perf_counter_ns() - t) / 1e6
        if not np.isfinite(values).all() or values.shape != (len(page),):
            raise ValueError("Invalid ORT scores")
    return values, setup, elapsed


def compare(pool, v1, v2, dest, progressive, expected=EXTERNAL):
    import onnxruntime as ort
    if sha(pool) != expected:
        raise ValueError("Pool SHA-256 differs from locked input")
    models = {"v1": v1, "v2": v2}
    stamps = check(models)
    data = load(pool)
    dest.mkdir(parents=True, exist_ok=False)
    proof = dict(pool=expected, version=ort.__version__, models=stamps, code=sha(Path(__file__)),
                 progressive=progressive)
    save(dest/"inputs.json", proof)
    opts = ort.SessionOptions()
    opts.intra_op_num_threads = 2
    opts.add_session_config_entry("session.intra_op.allow_spinning", "0")
    opts.enable_cpu_mem_arena = False
    ids = {c:i for i, c in enumerate(read(v2/"vocab.json")["tokens"])}
    sessions = [ort.InferenceSession(str(d/"lm_step.ort"), sess_options=opts,
                                    providers=["CPUExecutionProvider"]) for d in models.values()]
    scores = np.full((len(data), 2, max(len(r["choices"]) for r in data)), -np.inf, np.float32)
    compute = np.zeros((len(data), 2))
    setup = np.zeros_like(compute)
    with LoadSample() as load_stats:
        for i, row in enumerate(data):
            if len(row["choices"]) < 2:
                if row["choices"]:
                    scores[i, :, 0] = 0.
                continue
            for j in (i % 2, 1 - i % 2):
                values, setup[i, j], compute[i, j] = score(
                    sessions[j], ids, row["context"], row["choices"], progressive)
                scores[i, j, :len(values)] = values
    if check(models) != stamps or sha(pool) != expected:
        raise ValueError("Test inputs changed")
    np.savez(dest/"traces.npz", names=list(models), scores=scores, context=setup, calls=compute)
    counts = metrics(data, list(models), scores, setup + compute, "v2")
    save(dest/"report.json", dict(proof, counts=counts, load=load_stats, trace=sha(dest/"traces.npz")))
    for subset in ("all", "with", "without", "dialogue", "source/gov"):
        if subset not in counts:
            continue
        c = counts[subset]
        print(subset, c["n"], {k:b["top1"] for k, b in c["models"].items()})


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("input", type=Path)
    p.add_argument("destination", type=Path)
    p.add_argument("--v1", required=True, type=Path)
    p.add_argument("--v2", default=MS, type=Path)
    p.add_argument("--progressive", action="store_true")
    p.add_argument("--sha", default=EXTERNAL, help="Expected pool SHA-256, defaults to ctx-v1")
    a = p.parse_args()
    compare(a.input, a.v1, a.v2, a.destination, a.progressive, a.sha)
