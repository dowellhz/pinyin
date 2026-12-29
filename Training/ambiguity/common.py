"""Stable split rules. Run from repo root with PYTHONPATH=Training."""
from __future__ import annotations

from collections import defaultdict
import hashlib
import json
from pathlib import Path
import sys

_LEGACY = str(Path(__file__).resolve().parents[1] / "legacy")
if _LEGACY not in sys.path:
    sys.path.append(_LEGACY)
from prepare import ROOT, number

BASE=ROOT/"build/qp-train"
SCALE=BASE/"scale"
NEW=BASE/"ambiguity"
REF=SCALE/"results/compact-18000000-ctx8"
CHECKPOINT=SCALE/"results/compact-18000000.pt"
MS=ROOT/"build/smart/ms"
SEED=508343
WIDTH=8


def sha(path):
    with Path(path).open("rb") as f:
        return hashlib.file_digest(f,"sha256").hexdigest()


def save(path,obj):
    path=Path(path)
    tmp=path.with_suffix(path.suffix+".tmp")
    tmp.write_text(json.dumps(obj,ensure_ascii=False,indent=2)+"\n")
    tmp.replace(path)


def read(path):
    return json.loads(Path(path).read_text())


def rows(path):
    with Path(path).open() as f:
        for line in f: yield json.loads(line)


def dump(path,records):
    path=Path(path)
    tmp=path.with_suffix(path.suffix+".tmp")
    with tmp.open("w") as f:
        for row in records:
            print(json.dumps(row,ensure_ascii=False,separators=(",",":")),file=f)
    tmp.replace(path)


def unseen(key):
    # "Unseen" is relative to the new supervision ONLY, not the pre-trained models.
    return number("ambiguity-key-v1/"+key)%5==0


def lexical():
    mapping=defaultdict(set)
    for name in ("phrases","common","domains","spoken","base"):
        for line in (ROOT/"Data"/(name+".tsv")).read_text().splitlines():
            if not line or line.startswith("#"): continue
            t,k,_=line.split("\t")
            if len(t)==2: mapping[k.replace(" ","")].add(t)
    return {k:v for k,v in mapping.items() if len(v)>=2}


def partition(doc):
    return ("dev","eval","eval","eval")[number("ambiguity-doc-v1/"+doc)%4]
