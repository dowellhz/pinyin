"""Keep convincing literal input and abbreviated dictionary words stable."""
from functools import lru_cache

from combine import ordered
from decode import readings


@lru_cache(maxsize=16384)
def abbreviated(text, key):
    # Track whether at least one syllable has been abbreviated. A byte prefix
    # alone is never sufficient to protect an unrelated incomplete candidate.
    paths = {(0, False)}
    for ch in text:
        after = set()
        for syllable in readings(ch):
            if not syllable:
                continue
            options = {syllable, syllable[0]}
            if syllable.startswith(("zh", "ch", "sh")):
                options.add(syllable[:2])
            for part in options:
                for i, shortened in paths:
                    if key.startswith(part, i):
                        after.add((i + len(part), shortened or part != syllable))
        if not after:
            return False
        paths = after
    return (len(key), True) in paths


def protect(record):
    base = record["base"]
    if not base or not base[0][1]:
        return False
    word = base[0][0]
    p = record["probs"]
    if p[0] >= .75:
        return True
    if len(word) > 4:
        return False
    return p[1] + p[2] >= .35 or abbreviated(word, record["key"])


def select(record):
    return record["base"] if protect(record) else ordered(record)
