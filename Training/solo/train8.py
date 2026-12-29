"""Portable 8M inference, fine-tuning and export using only the public files.

This is a small-data entry point. The production CUDA runs use train_lm,
fit and boundary_fit with separate, filtered shards and development data.
"""
from __future__ import annotations

import argparse
from itertools import islice
import json
from pathlib import Path
import random
import re
import tempfile

import torch
import torch.nn.functional as F

from .model import BOS, LM, MAX_CTX, POS, Z
from .modern_model import MODERN_MAX_CTX, ModernLM, ModernLMv2
from .native import export
from .recipe8 import stages
from .training import dense, digest, fields, load_model, vocabulary, write_safetensors

PROJECT = Path(__file__).resolve().parents[2]
SMART = PROJECT / "Resources/Smart"
VOCAB = SMART / "vocab.json"
FP32 = PROJECT / "Training/weights/qingpin-8m.safetensors"
HAN = re.compile("[一-鿿]+")
PUNCT = "，。？！：；、"
CLEAN = re.compile(f"[一-鿿{PUNCT}]+")
FORMAT = str.maketrans(",.?!:;", PUNCT[:-1])


def save_weights(model, dest, vocab=VOCAB):
    if model.size != "8m" or sum(t.numel() for t in model.parameters()) not in (7_905_280, 7_914_240, 7_914_574, 9_978_958, 11_551_822):
        raise ValueError("Only the QingPin 8M network is supported")
    if dest.exists():
        raise FileExistsError(dest)
    tensors = {k: t.detach().cpu().contiguous() for k, t in model.named_parameters()}
    if any(t.dtype != torch.float32 or not torch.isfinite(t).all() for t in tensors.values()):
        raise ValueError("Training weights must be finite FP32")
    write_safetensors(tensors, str(dest), metadata={"qingpin_8m_vocab_sha256":digest(vocab)})


def validate_folder(path):
    for item in ("lm.qpc", "vocab.json", "LCCC-LICENSE"):
        if digest(path/item) != digest(SMART/item):
            raise ValueError(f"Export does not reproduce the bundled {item}")
    exported_meta = json.loads((path/"model.json").read_text())
    bundled_meta = {k: v for k, v in json.loads((SMART/"model.json").read_text()).items()
                    if k not in {"variants", "variants_parameters", "variants_source"}}
    if exported_meta != bundled_meta:
        raise ValueError("Export does not reproduce the bundled model.json")
    if not (SMART/"NOTICE").read_text().startswith((path/"NOTICE").read_text().rstrip()):
        raise ValueError("Export does not reproduce the bundled NOTICE")


def validate_recipe(info):
    manifest = json.loads((FP32.parent/"training.json").read_text())
    for field, key in (("weights_sha256", "source"), ("int8_sha256", "graph"),
                       ("vocabulary_sha256", "vocabulary"), ("parameters", "parameters")):
        if manifest[field] != info[key]:
            raise ValueError(f"Training metadata mismatch: {field}")
    shards = {}
    for entry, step in zip(manifest["stages"], stages(), strict=True):
        if (entry["name"], entry["script"], entry["arguments"]) != step:
            raise ValueError("Training recipe differs from the recorded run")
        if step[0] in ("base", "extend8"):
            path = FP32.parent/(step[0]+"-schedule.json")
            if digest(path) != entry["schedule_sha256"]:
                raise ValueError("Pretraining schedule checksum mismatch")
            for source, epochs in json.loads(path.read_text()).items():
                for epoch in epochs:
                    for name, data in epoch.items():
                        if (data["vocab"] != info["vocabulary"] or data["source"] != source
                                or shards.setdefault(name, data) != data):
                            raise ValueError("Inconsistent pretraining shard metadata")
    if (len(shards) != manifest["pretraining_shards"] or
            sum(v["chars"] for v in shards.values()) != manifest["pretraining_characters"]):
        raise ValueError("Pretraining corpus totals disagree")
    post = manifest["post_training"]
    if (post["parent"] != manifest["stages"][-1]["name"] or post["name"] != "mark8"
            or post["script"] != "mark8.py" or not Path(__file__).with_name(post["script"]).is_file()
            or post["trainable_parameters"] != 256 or post["challenge_included"] is not False):
        raise ValueError("Inconsistent post-training metadata")
    direct = manifest["direct_names"]
    if (direct["parent"] != post["name"] or direct["name"] != "name8" or
            direct["script"] != "name8.py" or direct["context_chars"] != 0 or
            direct["trainable_parameters"] != 3 * 256 or
            direct["examples_sha256"] != digest(PROJECT / "Training/examples/name8.tsv") or
            direct["scores_sha256"] != digest(SMART.parent / "name-scores.json")):
        raise ValueError("Inconsistent name ranking metadata")


def verify():
    from . import name8
    info = json.loads((SMART/"model.json").read_text())
    if info["source"] != digest(FP32) or info["vocabulary"] != digest(VOCAB):
        raise ValueError("Wrong FP32 model or vocabulary")
    validate_recipe(info)
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder)/"Smart"
        export(FP32, path, root=SMART)
        validate_folder(path)
    name8.verify()
    print(f"Verified training recipe, {info['parameters']:,} FP32 parameters and byte-identical INT8 bundle")


def phrases(path, ids):
    """Cut on unknown input. Never glue unrelated fragments across a line break."""
    with path.open(encoding="utf-8-sig") as stream:
        for line in stream:
            for region in CLEAN.finditer(line.translate(FORMAT)):
                tokens = []
                for char in region[0] + "\n":
                    if char in ids:
                        tokens.append(ids[char])
                    elif char in PUNCT:
                        if tokens and tokens[-1] != 1:
                            tokens.append(1)
                    else:
                        if tokens and tokens[-1] == 1:
                            tokens.pop()
                        # One preceding context per non-overlapping target chunk.
                        for start in range(0, len(tokens), POS):
                            sample = tokens[start:start+POS]
                            if any(t >= 4 for t in sample):
                                yield [BOS, *sample]
                        tokens.clear()


def context_window(model):
    return MODERN_MAX_CTX if isinstance(model, (ModernLM, ModernLMv2)) else MAX_CTX


def alternatives(path, ids, max_ctx=MODERN_MAX_CTX):
    with path.open(encoding="utf-8-sig") as stream:
        for i, line in enumerate(stream, 1):
            if not line.strip():
                continue
            row = json.loads(line)
            if not isinstance(row, dict):
                raise ValueError(f"Expected a JSON object on line {i}")
            words, ctx = row.get("choices"), row.get("context", "")
            if (not isinstance(ctx, str) or not isinstance(words, list) or not 2 <= len(words) <= 8
                    or not all(isinstance(s, str) and 1 <= len(s) <= 12 and HAN.fullmatch(s)
                               and all(c in ids for c in s) for s in words)
                    or len(set(words)) != len(words)
                    or row.get("target") not in words):
                raise ValueError(f"Invalid ranking example on line {i}")
            label = words.index(row["target"])
            yield [fields(ctx.translate(FORMAT), w, ids, max_ctx=max_ctx) for w in words], label


def batches(factory, count, seed):
    rng = random.Random(seed)
    batch = []
    while True:
        made = False
        stream = factory()
        while block := list(islice(stream, 2048)):
            made = True
            rng.shuffle(block)
            for sample in block:
                batch.append(sample)
                if len(batch) == count:
                    yield batch
                    batch = []
        if not made:
            raise ValueError("No usable records in the supplied data")


def language_loss(model, samples, device):
    ids = torch.zeros((len(samples), max(map(len, samples))), dtype=torch.long)
    for i, row in enumerate(samples):
        ids[i, :len(row)] = torch.tensor(row, dtype=torch.long)
    ids = ids.to(device)
    labels = ids[:, 1:]
    mask = labels >= 4
    hidden = model.hidden(ids[:, :-1])[mask]
    logits = F.linear(hidden, model.emb.weight, model.bias)
    return F.cross_entropy(logits, labels[mask]) + .04 * (torch.logsumexp(logits, -1) - Z).square().mean()


def ranking_loss(model, samples, device):
    max_ctx = context_window(model)
    groups, labels = zip(*samples)
    flat = [item for g in groups for item in g]
    scores = model.sparse_scores(*dense(flat, max_ctx+12, device))
    scale = torch.tensor([sum(len(w) for _, w in g) / len(g) for g in groups], device=device)
    parts = scores.split([len(g) for g in groups])
    padded = torch.nn.utils.rnn.pad_sequence(parts, batch_first=True, padding_value=-1e4)
    return F.cross_entropy(padded * scale[:, None].pow(.85), torch.tensor(labels, device=device))


def predict(model, context, choices):
    if not choices or len(choices) > 32 or any(not 1 <= len(word) <= 24 for word in choices):
        raise ValueError("Expected 1 to 32 candidates of 1 to 24 characters")
    ids = vocabulary(VOCAB)
    if any(any(c not in ids for c in word) for word in choices):
        raise ValueError("Candidate outside the released vocabulary")
    max_ctx = context_window(model)
    examples = [fields(context.translate(FORMAT), word, ids, max_ctx=max_ctx) for word in choices]
    with torch.inference_mode():
        scores = model.sparse_scores(*dense(examples, max_ctx+24, "cpu")).tolist()
    return sorted(zip(choices, scores, strict=True), key=lambda pair:-pair[1])


def fine_tune(a):
    if not (a.corpus or a.rank):
        raise ValueError("Supply a UTF-8 --corpus or --rank file")
    if (a.steps < 1 or a.batch < 1 or not 0 < a.lr < .01 or
            a.random_init and a.weights is not None):
        raise ValueError("Invalid training configuration")
    torch.manual_seed(a.seed)
    device = torch.device(a.device)
    source = a.weights or FP32
    if not a.random_init and source.suffix != ".safetensors":
        raise ValueError("Expected a QingPin .safetensors file")
    model = (ModernLM("8m") if a.random_init else load_model(source, VOCAB)).to(device).train()
    ids = vocabulary(VOCAB)
    max_ctx = context_window(model)
    corpus = batches(lambda:phrases(a.corpus, ids), a.batch, a.seed) if a.corpus else None
    rank = batches(lambda:alternatives(a.rank, ids, max_ctx=max_ctx), a.batch, a.seed + 1) if a.rank else None
    opt = torch.optim.AdamW(model.parameters(), lr=a.lr, betas=(.9, .98), weight_decay=0.)
    a.out.mkdir(parents=True, exist_ok=False)
    for i in range(1, a.steps+1):
        opt.zero_grad(set_to_none=True)
        losses = {}
        if corpus:
            losses["language"] = language_loss(model, next(corpus), device)
        if rank:
            losses["rank"] = ranking_loss(model, next(rank), device)
        total = sum(losses.values())
        if not torch.isfinite(total):
            raise FloatingPointError("Nonfinite loss")
        total.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 1., error_if_nonfinite=True)
        opt.step()
        if i in (1, a.steps) or i % 50 == 0:
            print(i, {k:round(v.detach().item(), 6) for k, v in losses.items()}, flush=True)
    path = a.out/"model.safetensors"
    save_weights(model, path)
    export(path, a.out/"Smart", root=SMART)
    stats = dict(steps=a.steps, seed=a.seed, batch=a.batch, lr=a.lr, device=a.device,
                 torch=torch.__version__, start=None if a.random_init else digest(source),
                 sha256=digest(path), vocab=digest(VOCAB), corpus=bool(a.corpus), rank=bool(a.rank))
    (a.out/"run.json").write_text(json.dumps(stats, indent=2)+"\n")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    modes = p.add_subparsers(dest="action", required=True)
    modes.add_parser("verify")
    pack = modes.add_parser("pack", help="Convert an 8M training checkpoint to FP32 safetensors")
    pack.add_argument("checkpoint", type=Path)
    pack.add_argument("output", type=Path)
    infer = modes.add_parser("score")
    infer.add_argument("--weights", type=Path, default=FP32)
    infer.add_argument("--context", default="")
    infer.add_argument("candidates", nargs="+")
    train = modes.add_parser("train")
    train.add_argument("--corpus", type=Path)
    train.add_argument("--rank", type=Path)
    train.add_argument("--out", type=Path, required=True, help="New output directory")
    train.add_argument("--weights", type=Path)
    train.add_argument("--random-init", action="store_true")
    train.add_argument("--steps", type=int, default=50)
    train.add_argument("--batch", type=int, default=16)
    train.add_argument("--lr", type=float, default=5e-6)
    train.add_argument("--device", choices=("cpu", "cuda"), default="cpu")
    train.add_argument("--seed", type=int, default=20261225)
    a = p.parse_args()
    torch.set_num_threads(2)
    if a.action == "verify":
        verify()
    elif a.action == "pack":
        model = load_model(a.checkpoint, VOCAB)
        a.output.parent.mkdir(parents=True, exist_ok=True)
        save_weights(model, a.output)
        print(digest(a.output), a.output)
    elif a.action == "score":
        if a.weights.suffix != ".safetensors":
            p.error("Expected .safetensors weights")
        for word, score in predict(load_model(a.weights, VOCAB).eval(), a.context, a.candidates):
            print(f"{score:.5f}\t{word}")
    else:
        fine_tune(a)


if __name__ == "__main__":
    main()
