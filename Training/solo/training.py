"""Shared validation, vocabulary and checkpoint support. No reference model needed."""
from __future__ import annotations

from collections import Counter, defaultdict
from pathlib import Path
import hashlib
import json
import os
import subprocess

import numpy as np
import torch

if __package__:
    from .model import BOS, MAX_CTX, VOCAB, LM
    from .modern_model import ModernLM
else:
    from model import BOS, MAX_CTX, VOCAB, LM
    from modern_model import ModernLM


def digest(path):
    with Path(path).open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def vocabulary(path="vocab.json"):
    tokens = json.loads(Path(path).read_text())["tokens"]
    if len(tokens) != VOCAB or len(set(tokens)) != VOCAB or tokens[:4] != ["<pad>", "<unk>", "<bos>", "<eos>"]:
        raise ValueError("Bad vocabulary")
    return {t: i for i, t in enumerate(tokens)}


def gpu_setup(seed):
    def query(name):
        return subprocess.check_output(
            ["nvidia-smi", "-i", "0", "--query-"+name, "--format=csv,noheader,nounits"], text=True).strip()

    if query("compute-apps=pid") or int(query("gpu=memory.free")) < 10000:
        raise SystemExit("GPU 0 in use or low on VRAM. No training started.")
    torch.manual_seed(seed)
    torch.set_num_threads(2)
    torch.set_float32_matmul_precision("high")
    print(torch.__version__, torch.cuda.get_device_name(0), torch.cuda.is_bf16_supported(), flush=True)


def dump(path, value):
    temp = Path(str(path) + ".part")
    torch.save(value, temp)
    os.replace(temp, path)


def load_model(path, vocab="vocab.json", device="cpu"):
    ck = checkpoint(path)
    if digest(vocab) != ck["vocab"]:
        raise ValueError("Checkpoint/vocabulary mismatch")
    arch = ck.get("arch") or ck.get("args", {}).get("arch")
    if arch == "qpcaus06" or "layers.0.gate_up.weight" in ck["model"]:
        m = ModernLM(ck.get("args", {}).get("size", "8m"))
        clean_sd = {k.replace("_orig_mod.", ""): v for k, v in ck["model"].items()
                    if not k.endswith(("rope_cos", "rope_sin"))}
        m.load_state_dict(clean_sd, strict=True)
        return m.to(device)
    m = LM(ck["args"].get("size","8m"))
    m.load_state_dict(ck["model"])
    return m.to(device)


def checkpoint(path):
    if Path(path).suffix == ".safetensors":
        from safetensors import safe_open
        with safe_open(str(path), framework="pt", device="cpu") as data:
            meta = data.metadata() or {}
            if set(meta) != {"qingpin_8m_vocab_sha256"}:
                raise ValueError("Expected QingPin 8M weights and vocabulary checksum")
            weights = {k: data.get_tensor(k) for k in data.keys()}
        n_params = sum(t.numel() for t in weights.values())
        if (n_params not in (7_905_280, 7_914_240) or
                any(t.dtype != torch.float32 or not torch.isfinite(t).all() for t in weights.values())):
            raise ValueError("Invalid 8M FP32 parameters")
        arch = "qpcaus06" if n_params == 7_914_240 else "qpcaus01"
        return dict(args={"size": "8m", "arch": arch}, arch=arch,
                    vocab=meta["qingpin_8m_vocab_sha256"], model=weights)
    with torch.serialization.safe_globals([Counter]):
        return torch.load(path, map_location="cpu", weights_only=True)


def fields(ctx, word, ids):
    return ([BOS] + [ids.get(c, 1) for c in ctx[-MAX_CTX:]], [ids.get(c, 1) for c in word])


def dense(inputs, width, device):
    data = np.zeros((len(inputs), width+1), np.int32)
    mask = np.zeros((len(inputs), width), bool)
    for i, (left, right) in enumerate(inputs):
        if not right or len(left) + len(right) > width+1:
            raise ValueError("Invalid candidate length")
        data[i, :len(left)+len(right)] = left+right
        mask[i, len(left)-1:len(left)+len(right)-1] = True
    return torch.from_numpy(data).to(device), torch.from_numpy(mask).to(device)


class Valid:
    """Pre-encode the same ordered candidates. A missing gold is always wrong."""
    def __init__(self, path, ids, device="cuda", limit=None):
        self.path = str(path)
        self.device = device
        groups = defaultdict(list)
        labels, ranks = [], []
        with Path(path).open() as f:
            for i, line in enumerate(f):
                if limit is not None and i >= limit:
                    break
                r = json.loads(line)
                choices = r["choices"]
                if len(set(choices)) != len(choices) or len(choices) > 8:
                    raise ValueError("Invalid candidates")
                labels.append(choices.index(r["target"]) if r["target"] in choices else -1)
                ranks.append(len(choices))
                if len(choices) < 2 or labels[-1] < 0:
                    continue
                for j, word in enumerate(choices):
                    a, b = fields(r["context"], word, ids)
                    width = ((len(a)+len(b)-2)//8+1)*8
                    groups[width].append((i*8+j, (a, b)))
        self.labels = torch.tensor(labels, device=device)
        self.init = torch.full((len(labels), 8), -1e4, device=device)
        self.init[:, 0] = 0
        self.batches = []
        for width, group in sorted(groups.items()):
            indices, items = zip(*group)
            index = torch.tensor(indices, device=device)
            seq, mask = dense(items, width, device)
            chunk = max(64, 65536//width)
            for s in range(0, len(items), chunk):
                t = s+chunk
                self.batches.append((index[s:t], seq[s:t], mask[s:t]))
        print("validation", path, len(labels), "reachable", sum(y>=0 for y in labels), flush=True)

    @torch.no_grad()
    def predictions(self, lm, amp=True):
        lm.eval()
        result = self.init.clone()
        with torch.autocast("cuda", dtype=torch.bfloat16, enabled=amp and self.device=="cuda"):
            for index, seq, mask in self.batches:
                scores = lm.sparse_scores(seq, mask)
                result.view(-1).index_copy_(0, index, scores.float())
        return result

    def evaluate(self, lm, amp=True):
        scores = self.predictions(lm, amp)
        p = torch.tensor([0., .03, .06, .1, .16, .24, .35, .5, .75, 1.], device=self.device)
        prior = p[:, None, None] * torch.log(torch.arange(1, 9, device=self.device))
        wins = ((scores[None, :, :] - prior).argmax(-1) == self.labels).sum(-1)
        return wins.tolist()
