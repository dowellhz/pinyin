"""Conservative, answer-free combination of direct, repaired and abbreviated readings."""
from math import log


def ordered(record, margin=2., cap=3, beam_margin=1.):
    """Each result is (text, used_entire_input). Preserve prefix choices for long sentences."""
    keys, base = record["key"], record["base"]
    p, lm = record["probs"], record["lm"]
    direct = record["direct"]
    original = base[0][0] if base and base[0][1] and base[0][0] in lm else None
    if not 3 <= len(keys) <= 40 or (original and len(original) > 10):
        return base
    initial, mixed = p[1:3]
    abbr, error = initial + mixed, p[3] + p[4]
    prior = lm.get(original, -7.25)
    # A strong existing reading wins unless there is clear evidence against it.
    # Deltas use a common length for both hypotheses, to avoid rewarding fragments.
    def improvement(word):
        n = min(len(word), len(original or word), 8)
        return (lm[word] - prior) * max(n, 2) ** .80

    candidates = {}
    if abbr > .78 and direct:
        for j, word in enumerate(direct[:8]):
            if original and len(word) != len(original):
                continue
            if len(word) >= 3:
                candidates[word] = improvement(word) - .32 * log(1+j) - .65

    for corrected, source, prob, rank, words in record["others"]:
        if rank >= cap:
            continue
        if source == "edit":
            if error < .07:
                continue
            evidence = .62 * log(max(error, 1e-6) / max(1.-error, .03))
            evidence += .66 * log(max(prob, 1e-6))
        else:
            if abbr < .65:
                continue
            evidence = .30 * log(max(prob, 1e-7)) + .9 * mixed
        for j, word in enumerate(words):
            if len(word) < 3 or lm[word] < -7.5:
                continue
            value = improvement(word) + evidence - .7 * log(1+j)
            candidates[word] = max(candidates.get(word, -1e9), value)

    # Constrained language-model search only on likely abbreviations.
    # No change to short literal expansions (e.g. a two-letter dictionary code).
    if abbr > .75 and (not original or len(original) >= 3):
        for word, score, cost in record.get("beam", ()):
            if score < -6.75:
                continue
            n = min(len(word), len(original or word), 8)
            advantage = (score - prior) * n ** .80 + .55 * cost
            value = advantage + margin - beam_margin
            candidates[word] = max(candidates.get(word, -1e9), value)

    if not candidates:
        return base
    best, delta = max(candidates.items(), key=lambda kv: kv[1])
    if best == original or delta < margin:
        return base
    # Single full sentence on the first page. No other long completion is
    # inserted before the prefix alternatives.
    rest = [(w, whole) for w, whole in base if w != best and
            not (len(best) >= 5 and whole and len(w) >= 5)]
    return [(best, True)] + rest[:7]
