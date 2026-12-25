"""Key-only proposals for the offline decoder; no words or reference answers required."""
from collections import defaultdict
import math

import torch

from channel import EDITS, apply_edit, letters


def edit_beam(key, probabilities, indices, limit):
    scores = defaultdict(float)
    for p, j in zip(probabilities, indices):
        candidate = apply_edit(key, j)
        if candidate and 1 < len(candidate) <= 63 and candidate != key:
            scores[candidate] += p
    return sorted(scores.items(), key=lambda r: (-r[1], r[0]))[:limit]


def expand_beam(key, syllables, scores, indexes, limit):
    # Best paths for mixed initials. "sh" may represent one initial or s+h.
    beam = [("", 0.0)]
    for i, c in enumerate(key):
        pool = {}
        for label, logp in zip(indexes[i], scores[i]):
            part = syllables[label - 1] if label else c
            digraph = i and part[:2] in ("zh", "ch", "sh") and key[i-1:i+1] == part[:2]
            if not part.startswith(c) and not digraph:
                continue
            for prefix, total in beam:
                if digraph:
                    if not prefix.endswith(part[0]):
                        continue
                    text = prefix + part[1:]
                else:
                    text = prefix + part
                if len(text) <= 63:
                    pool[text] = max(pool.get(text, -math.inf), total + logp)
        beam = sorted(pool.items(), key=lambda t: (-t[1], t[0]))[:limit+1]
        if not beam:
            return []
    return [(s, math.exp(logp)) for s, logp in beam if s != key][:limit]


@torch.inference_mode()
def propose(model, keys, limit=5, batch=128):
    if not 1 <= limit <= 16:
        raise ValueError("Expected a small proposal beam")
    device = model.emb.weight.device
    for start in range(0, len(keys), batch):
        chunk = keys[start:start+batch]
        seq = [letters(k) for k in chunk]
        width = max(map(len, seq))
        data = torch.tensor([s + [0] * (width-len(s)) for s in seq], device=device)
        mode, repairs, expand = model(data)
        modes = mode.softmax(1).tolist()
        # Only expand the subset for which abbreviations are plausible.
        edit_scores, edit_classes = repairs.softmax(1).topk(min(width * EDITS, limit*4), 1)
        edit_scores, edit_classes = edit_scores.tolist(), edit_classes.tolist()
        selected = [j for j, p in enumerate(modes) if p[1]+p[2] >= .075]
        which = {j: i for i, j in enumerate(selected)}
        log_scores, labels = expand[selected].log_softmax(2).topk(min(10, expand.size(2)), 2)
        log_scores, labels = log_scores.tolist(), labels.tolist()
        for j, key in enumerate(chunk):
            edits = edit_beam(key, edit_scores[j], edit_classes[j], limit)
            expansions = []
            if j in which:
                i = which[j]
                expansions = expand_beam(key, model.syllables, log_scores[i], labels[i], limit)
            yield dict(modes=modes[j], edits=edits, expansions=expansions)
