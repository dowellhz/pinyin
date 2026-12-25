from collections import Counter
from .data import *


def main():
    texts,docs=prior()
    counts=Counter()
    for source,n in [("chat",240000),("web",35)]:
        for sid,raw in documents(source,0,n):
            if source+"/"+sid in docs: continue
            if source=="chat":
                for turn in json.loads(raw): counts.update(turn)
            else: counts.update(raw)
    # Cover all public decoder entries first, then common characters from training sources.
    primary=set()
    for name in ("common","phrases","rime-ice","spoken","domains","cities","places","given","surnames"):
        with (ROOT/"Data"/(name+".tsv")).open() as f:
            for line in f:
                if line.startswith("#") or not line.strip(): continue
                primary.update(line.strip().split("\t")[int(name=="rime-ice")])
    primary={c for c in primary if "一"<=c<="鿿"}
    chars=sorted((chr(i) for i in range(0x4e00,0xa000)),
                 key=lambda c:(-int(c in primary),-counts[c],ord(c)))
    vocab=["<pad>","<unk>","<bos>","<eos>"]+chars[:12284]
    assert len(set(vocab))==12288
    print(len(primary),len(primary-set(vocab)),len(vocab))
    save(OUT/"vocab.json",dict(tokens=vocab))


if __name__=="__main__": main()
