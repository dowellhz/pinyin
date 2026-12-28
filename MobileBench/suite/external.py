"""Prepare a fixed, out-of-project check. Do not use output to build words.bin."""
import csv
import hashlib
import re
import sys
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from Tools.lexicon import base_entries

UD_BLOB = '4e0ba003ca267a21857185c73c2cab755ab6fe4f'


def prepare(source, output):
    raw = source.read_bytes()
    if hashlib.sha1(b'blob %d\0' % len(raw) + raw).hexdigest() != UD_BLOB:
        raise ValueError('Expected the pinned UD Chinese GSDSimp test file')
    # Use the old, immutable pronunciation table, never a tested build's output.
    variants = defaultdict(set)
    for word, sounds, _ in base_entries():
        variants[word].add(''.join(sounds))
    readings = {w: next(iter(v)) for w, v in variants.items() if len(v) == 1}
    excluded = set()
    for p in ['MobileBench/cases.tsv', 'MobileBench/suite/dev.tsv',
              'MobileBench/suite/holdout.tsv', 'Tests/RankingCases.tsv',
              'Experiments/MiniIME/cases.tsv', 'Experiments/MiniIME/check.tsv']:
        path = ROOT / p
        if not path.exists():
            continue
        for line in path.read_text().splitlines():
            excluded.update(line.split('\t'))
    # Never test a whole standalone lexicon entry as an independent sentence.
    excluded.update(variants)
    for f in ['phrases', 'places', 'domains']:
        excluded.update(row.split('\t')[0] for row in (ROOT / ('Data/'+f+'.tsv')).read_text().splitlines())
    rows = []
    for i, block in enumerate(raw.decode().strip().split('\n\n'), 1):
        tokens = [row.split('\t') for row in block.splitlines() if not row.startswith('#')]
        spans = []
        for j in range(len(tokens)):
            word = keys = ''
            for token in tokens[j:]:
                form = token[1]
                if (token[3] in ('PROPN', 'PUNCT', 'SYM', 'X') or
                        not re.fullmatch('[一-鿿]+', form) or form not in readings):
                    break
                word += form
                keys += readings[form]
                if len(word)>14 or len(keys)>63:
                    break
                if len(word)>=6 and keys not in excluded and word not in excluded:
                    spans.append((word, keys))
        if spans:
            # Longest continuous sequence of whole tokens; earliest wins ties.
            word, keys = max(spans, key=lambda s: len(s[0]))
            excluded.update([word, keys])
            rows.append((f'U{i:03d}', '外部书面语', '', keys, word))
    with output.open('w', encoding='utf8') as f:
        w = csv.writer(f, delimiter='\t', lineterminator='\n')
        w.writerow(('id', 'group', 'context', 'keys', 'target'))
        w.writerows(rows)
    print(len(rows), 'external spans')


if __name__ == '__main__':
    prepare(Path(sys.argv[1]), Path(sys.argv[2]))
