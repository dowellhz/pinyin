"""Offline, reproducible subset of rime-ice base.dict.yaml. See Data/NOTICE.md."""
import re
import sys
from pathlib import Path

from lexicon import ROOT, rime_base, read_tsv


def extract(source, output):
    known = {(w, parts) for w, parts, _ in rime_base()}
    for name in ('domains', 'phrases', 'places'):
        known.update((w, p) for w, p, _ in read_tsv(ROOT / 'Data' / (name+'.tsv')))
    extra = {}
    for line in source.read_text(encoding='utf-8').splitlines():
        fields = line.split('\t')
        if len(fields) != 3:
            continue
        word, reading, weight = fields
        if not re.fullmatch('[一-鿿]{2,3}', word) or not re.fullmatch('[a-z]{1,6}( [a-z]{1,6}){1,2}', reading):
            continue
        parts = tuple(reading.split())
        if (len(parts) != len(word) or not weight.isdecimal() or int(weight)<10000
                or (word, parts) in known):
            continue
        k = (word, reading)
        extra[k] = max(extra.get(k, 0), int(weight))
    with output.open('w', encoding='utf8') as f:
        f.write('# rime-ice base.dict.yaml · GPL-3.0 · see NOTICE.md\n')
        for (word, reading), weight in sorted(extra.items()):
            f.write(f'{word}\t{reading}\t{weight}\n')


if __name__ == '__main__':
    extract(Path(sys.argv[1]), ROOT / 'Data/common.tsv')
