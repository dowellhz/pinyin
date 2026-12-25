"""Character beam constrained to full and abbreviated syllables. CPU experiment."""
from collections import defaultdict
import json
import math
import re
import torch
from torch.nn import functional as F

from build_variants import LEGAL, NOISE, spell
from channel import letters, read_channel
from solo.model import BOS, Z
from solo.native import simulate
from solo.training import load_model


def segments(key, modes, copy, limit=2):
    """Find the most likely segmentations from typed letters and copy likelihoods."""
    if not 3 <= len(key) <= 35 or modes[1] + modes[2] < .65:
        return []
    n = len(key)
    paths = [[] for _ in range(n + 1)]
    paths[0].append((0., ()))
    for i in range(n):
        edges = []
        for j in range(i + 1, min(i+6, n) + 1):
            part = key[i:j]
            if part in LEGAL:
                score = sum(math.log(max(1e-6, x)) for x in copy[i:j])
                edges.append((j, part, score))
            if j == i + 1 or part in ("zh", "ch", "sh"):
                score = math.log(max(1e-6, 1.-copy[j-1]))
                if j > i + 1:
                    score += math.log(max(1e-6, copy[i]))
                edges.append((j, "*" + part, score))
        for weight, parts in sorted(paths[i], reverse=True)[:10]:
            if len(parts) >= 8:
                continue
            for end, token, score in edges:
                paths[end].append((weight + score, parts + (token,)))
    result = []
    for score, path in paths[n]:
        count = sum(t.startswith("*") for t in path)
        if count and 3 <= len(path) <= 8:
            prob = modes[1 if count == len(path) else 2]
            result.append((score + math.log(max(prob, 1e-6)), path))
    result.sort(reverse=True)
    if not result:
        return []
    return [(v-result[0][0], t) for v, t in result[:limit] if v >= result[0][0]-3.]


def step(lm, tokens, position, cache):
    """One causal step. Cache axis zero indexes prefixes, not sentences."""
    h = lm.emb(tokens) + lm.pos.weight[position]
    updated = []
    for i, block in enumerate(lm.layers):
        q, k, v = block.qkv(block.attn_ln(h)).reshape(len(h), 3, block.heads, 1, 64).unbind(1)
        if cache:
            k = torch.cat((cache[i][0], k), dim=2)
            v = torch.cat((cache[i][1], v), dim=2)
        updated.append((k, v))
        attn = F.scaled_dot_product_attention(q, k, v)
        h = h + block.proj(attn.reshape(len(h), -1))
        h = h + block.ffn(h)
    return lm.out_ln(h), updated


def reading_table(tokens, cutoff=6000):
    table = defaultdict(list)
    for i, token in enumerate(tokens[:cutoff]):
        if not re.fullmatch("[一-鿿]", token):
            continue
        seq = spell(token)
        if not seq:
            continue
        s, = seq
        table[s].append(i)
        table["*" + s[0]].append(i)
        if s.startswith(("zh", "ch", "sh")):
            table["*" + s[:2]].append(i)
    return table


def beam_batch(lm, table, paths, width):
    batch, length = len(paths), len(paths[0])
    seq = torch.full((batch, 1, 1), BOS)
    scores = torch.zeros((batch, 1))
    cache = []
    for j in range(length):
        ids = [table[p[j]] for p in paths]
        choices = torch.zeros((batch, max(max(map(len, ids)), width)), dtype=torch.long)
        for i, row in enumerate(ids):
            choices[i, :len(row)] = torch.tensor(row)
        prev = seq.size(1)
        state, cache = step(lm, seq[:, :, -1].reshape(-1), j, cache)
        values = torch.bmm(state.view(batch, prev, -1), lm.emb(choices).transpose(1, 2))
        values += (lm.bias[choices] - Z).unsqueeze(1)
        values += scores.unsqueeze(2)
        values.masked_fill_((choices == 0).unsqueeze(1), -1e6)
        scores, offsets = values.flatten(1).topk(width, 1)
        origin = offsets // choices.size(1)
        index = (torch.arange(batch).unsqueeze(1) * prev + origin).flatten()
        prev_seq = seq.flatten(0, 1).index_select(0, index).reshape(batch, width, j+1)
        new = choices.gather(1, offsets % choices.size(1))
        seq = torch.cat((prev_seq, new.unsqueeze(2)), dim=2)
        if j + 1 < length:
            cache = [(k.index_select(0, index), v.index_select(0, index)) for k, v in cache]
    return seq[:, :, 1:].tolist(), (scores / length).tolist()


def compatible(text, path):
    readings = spell(text)
    if len(readings) != len(path) or NOISE.search(text):
        return False
    return all(s.startswith(t[1:]) if t.startswith("*") else s == t for s, t in zip(readings, path))


@torch.inference_mode()
def search(keys, modes, channel, weights, vocabulary, width=12):
    torch.set_num_threads(3)
    tokens = json.loads(vocabulary.read_text())["tokens"]
    table = reading_table(tokens)
    plan = defaultdict(list)
    net = read_channel(channel)
    for i in range(0, len(keys), 128):
        batch = keys[i:i+128]
        inputs = [letters(k) for k in batch]
        size = max(map(len, inputs))
        x = torch.tensor([v + [0]*(size-len(v)) for v in inputs])
        copy = net(x)[2].softmax(2)[:, :, 0].tolist()
        for k, probs in zip(batch, copy):
            for cost, path in segments(k, modes[k], probs):
                if all(t in table for t in path):
                    plan[len(path)].append((k, cost, path))
    lm = simulate(load_model(weights, vocabulary)).eval()
    output = defaultdict(list)
    for n, jobs in sorted(plan.items()):
        for i in range(0, len(jobs), 64):
            batch = jobs[i:i+64]
            ids, values = beam_batch(lm, table, [x[2] for x in batch], width)
            for (k, cost, path), candidates, scores in zip(batch, ids, values):
                for seq, score in zip(candidates, scores):
                    if score < -12:
                        continue
                    text = "".join(tokens[v] for v in seq)
                    if compatible(text, path):
                        output[k].append([text, score, cost])
    return output
