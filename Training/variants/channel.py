"""A compact channel model for noisy Pinyin. No Chinese text enters this network."""
import gzip
import hashlib
import json
import string
from pathlib import Path

import torch
from torch import nn
import torch.nn.functional as F

CATEGORIES = ("clean", "initials", "mixed", "keyboard", "phonetic")
ALPHABET = string.ascii_lowercase
EOS = 27
DROP, SWAP, ADD, CHANGE = 0, 1, 2, 28
EDITS = CHANGE + 26
PADDING = -100


def digest(path):
    with Path(path).open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def examples(root):
    root = Path(root)
    manifest = json.loads((root / "manifest.json").read_text())
    data = root / "variants.jsonl.gz"
    if (manifest["schema"] != 2 or not manifest["synthetic"]
            or digest(data) != manifest["output"] or manifest["rows"] != 4 * manifest["per_type"]):
        raise ValueError("Unverified input data")
    with gzip.open(data, "rt", encoding="utf-8") as f:
        rows = [json.loads(line) for line in f]
    if (len(rows) != manifest["rows"] or len({r["unit"] for r in rows}) != len(rows)
            or len({r["target"] for r in rows}) != len(rows)):
        raise ValueError("Incomplete or duplicated examples")
    return rows, manifest


def letters(key):
    if not 0 < len(key) <= 63 or any(c not in ALPHABET for c in key):
        raise ValueError("Invalid spelling")
    return [ord(c) - 96 for c in key] + [EOS]


def apply_edit(key, index):
    i, action = divmod(index, EDITS)
    if i > len(key) or i < 0:
        return None
    a, z = key[:i], key[i:]
    if action == DROP:
        return a + z[1:] if z else None
    if action == SWAP:
        return a + z[1] + z[0] + z[2:] if len(z) > 1 and z[0] != z[1] else None
    if action < CHANGE:
        return a + ALPHABET[action - ADD] + z
    char = ALPHABET[action - CHANGE]
    return a + char + z[1:] if z and char != z[0] else None


def edit_label(row):
    raw, full, op = row["keys"], row["clean"], row["edit"]
    if row["category"] == "phonetic":
        i = next((j for j, (a, b) in enumerate(zip(raw, full)) if a != b), min(len(raw), len(full)))
        op = "omit" if len(raw) < len(full) else "insert"
    else:
        i = row["letter"]
    if op == "omit":
        action = ADD + ALPHABET.index(full[i])
    elif op in ("repeat", "insert"):
        action = DROP
    elif op == "swap":
        action = SWAP
    elif op in ("diagonal", "adjacent"):
        action = CHANGE + ALPHABET.index(full[i])
    else:
        raise ValueError("Unknown perturbation")
    index = i * EDITS + action
    if apply_edit(raw, index) != full:
        raise ValueError("Incorrect inverse edit")
    return index


def expansion_labels(row, vocab):
    # An abbreviated syllable is expanded at its final typed letter. E.g. both
    # s and sh can map to shi. The copy label leaves full syllables alone.
    original, actions = "", []
    for i, syl in enumerate(row["syllables"]):
        if row["category"] == "mixed":
            part = syl if row["mask"][i] == "1" else syl[0]
        elif row["edit"] == "digraph" and syl.startswith(("zh", "ch", "sh")):
            part = syl[:2]
        else:
            part = syl[0]
        original += part
        actions.extend([0] * len(part))
        if part != syl:
            actions[-1] = vocab[syl]
    if original != row["keys"] or "".join(row["syllables"]) != row["clean"]:
        raise ValueError("Incorrect abbreviation alignment")
    return actions


class Block(nn.Module):
    def __init__(self, dim, dilation):
        super().__init__()
        self.norm = nn.LayerNorm(dim)
        self.conv = nn.Conv1d(dim, dim, 3, padding=dilation, dilation=dilation)
        self.drop = nn.Dropout(0.08)

    def forward(self, x, mask):
        z = self.conv((self.norm(x) * mask).transpose(1, 2)).transpose(1, 2)
        return x + self.drop(F.gelu(z))


class Channel(nn.Module):
    """Shared encoder with independent input-type, single-edit and expansion heads."""
    def __init__(self, syllables):
        super().__init__()
        self.syllables = tuple(syllables)
        dim = 48
        self.emb = nn.Embedding(EOS + 1, dim, padding_idx=0)
        self.blocks = nn.ModuleList(Block(dim, d) for d in [1, 1, 2, 4, 2, 1])
        self.norm = nn.LayerNorm(dim)
        self.kind = nn.Linear(2 * dim, len(CATEGORIES))
        self.repair = nn.Linear(dim, EDITS)
        self.expand = nn.Linear(dim, len(self.syllables) + 1)

    def forward(self, tokens):
        present = (tokens != 0).unsqueeze(2)
        x = self.emb(tokens)
        for layer in self.blocks:
            x = layer(x, present)
        x = self.norm(x)
        avg = (x * present).sum(dim=1) / present.sum(dim=1)
        peak = x.masked_fill(~present, -1e4).amax(dim=1)
        kind = self.kind(torch.cat([avg, peak], dim=1))
        edits = self.repair(x).masked_fill(~present, -1e4)
        return kind, edits.flatten(1), self.expand(x)


def read_channel(path, device="cpu"):
    from safetensors import safe_open
    with safe_open(str(path), framework="pt", device="cpu") as sf:
        metadata = sf.metadata()
        if metadata["format"] != "qp-channel-v1":
            raise ValueError("Unexpected channel checkpoint")
        model = Channel(json.loads(metadata["syllables"]))
        model.load_state_dict({k: sf.get_tensor(k) for k in sf.keys()})
    return model.eval().to(device)
