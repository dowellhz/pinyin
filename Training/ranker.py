"""QingPin candidate scoring prototype. Running this file only tests CPU tensors."""
import io
import json
import math
import os
from pathlib import Path

if __name__ == "__main__":
    os.environ["CUDA_VISIBLE_DEVICES"] = ""

import torch
from torch import nn

MAX_LENGTH = 48
VOCAB = 8192
WIDTH = 384


class Block(nn.Module):
    def __init__(self):
        super().__init__()
        self.norm = nn.LayerNorm(WIDTH)
        self.qkv = nn.Linear(WIDTH, 3*WIDTH)
        self.out = nn.Linear(WIDTH, WIDTH)
        self.mlp = nn.Sequential(nn.LayerNorm(WIDTH), nn.Linear(WIDTH, 1600),
                                 nn.GELU(), nn.Linear(1600, WIDTH))

    def forward(self, x, valid):
        batch, length, _ = x.shape
        q, k, v = self.qkv(self.norm(x)).view(batch, length, 3, 6, 64).permute(2, 0, 3, 1, 4).unbind()
        # All characters of this candidate are available. Different candidates
        # have separate attention maps and never see each other's positions.
        results = nn.functional.scaled_dot_product_attention(q, k, v, attn_mask=valid[:, None, None, :])
        x = x + self.out(results.transpose(1, 2).reshape(batch, length, WIDTH))
        return x + self.mlp(x)


class Ranker(nn.Module):
    def __init__(self):
        super().__init__()
        self.char = nn.Embedding(VOCAB, WIDTH, padding_idx=0)
        self.pos = nn.Embedding(MAX_LENGTH, WIDTH)
        self.layers = nn.ModuleList(Block() for _ in range(7))
        self.head = nn.Sequential(nn.LayerNorm(WIDTH), nn.Linear(WIDTH, 1, bias=False))

    def forward(self, ids):
        valid = ids.ne(0)
        x = self.char(ids) + self.pos(torch.arange(ids.shape[1], device=ids.device))
        for layer in self.layers:
            x = layer(x, valid)
        # Score the last non-padding character of each candidate.
        last = valid.sum(1)-1
        scores = self.head(x).squeeze(-1)
        return scores.gather(1,last[:,None]).squeeze(1)


def encode(context, word, lookup):
    if not 1 <= len(word) <= 24:
        raise ValueError("Expected a nonempty Chinese candidate of at most 24 characters")
    return ([lookup.get(c, 1) for c in context[-23:]] + [2] +
            [lookup.get(c, 1) for c in word])


def batch(rows, lookup):
    # Only complete, naturally recalled examples can enter the ranking loss.
    # Score all real choices together. Pad logits, never the candidate set.
    sequences, sizes, labels = [], [], []
    for row in rows:
        words = row["choices"]
        if not 2 <= len(words) <= 8 or len(set(words)) != len(words):
            raise ValueError("Expected a distinct candidate set")
        labels.append(words.index(row["target"]))
        sizes.append(len(words))
        sequences.extend(encode(row["context"], w, lookup) for w in words)
    length = max(map(len, sequences))
    return (torch.tensor([s+[0]*(length-len(s)) for s in sequences], dtype=torch.long),
            sizes, torch.tensor(labels, dtype=torch.long))


def logits(scores, sizes):
    return nn.utils.rnn.pad_sequence(scores.float().split(sizes), batch_first=True,
                                    padding_value=-math.inf)


def selfcheck():
    torch.set_num_threads(2)
    torch.manual_seed(17)
    rows = [dict(context="准备", choices=["旅行", "履行", "绿荫"], target="旅行"),
            dict(context="认真", choices=["旅行", "履行"], target="履行")]
    lookup = {c: i+3 for i, c in enumerate("准备认真旅行履行绿荫")}
    ids, sizes, labels = batch(rows, lookup)
    model = Ranker()
    opt = torch.optim.AdamW(model.parameters(), lr=1e-5, foreach=False)
    scores = model(ids)
    loss = nn.functional.cross_entropy(logits(scores, sizes), labels)
    loss.backward()
    norm = nn.utils.clip_grad_norm_(model.parameters(), 1., error_if_nonfinite=True)
    if not torch.isfinite(loss) or norm <= 0:
        raise RuntimeError("Invalid loss or gradient")
    opt.step()
    opt.zero_grad(set_to_none=True)
    with torch.inference_mode():
        ref = model.eval()(ids)
        torch.testing.assert_close(ref.flip(0), model(ids.flip(0)))
        torch.testing.assert_close(ref, model(nn.functional.pad(ids, (0, 3))), atol=1e-5, rtol=1e-4)
        with io.BytesIO() as buf:
            torch.save(model.state_dict(), buf)
            buf.seek(0)
            loaded = Ranker().eval()
            loaded.load_state_dict(torch.load(buf, weights_only=True, map_location="cpu"))
            torch.testing.assert_close(ref, loaded(ids))
    if torch.cuda.is_initialized():
        raise RuntimeError("Unexpected CUDA initialization")
    print(json.dumps(dict(torch=str(torch.__version__), cuda_build=torch.version.cuda,
                          device=ids.device.type, cuda_initialized=torch.cuda.is_initialized(),
                          parameters=sum(p.numel() for p in model.parameters()),
                          synthetic_loss=loss.item(), restore=True)))


if __name__ == "__main__":
    selfcheck()
