"""Build teacher tasks solely from public training data plus separate validation probes."""
import gzip
import hashlib
import json
from pathlib import Path
import random
import numpy as np

ROOT=Path("build/qp-train/scale")


def main():
    # Select pairs independent of Qwen results. Keep direct private-name samples out.
    rng=random.Random(2579)
    dest=ROOT/"qwen"
    dest.mkdir(exist_ok=True)
    with (dest/"pairs.jsonl").open("x") as out:
        for i in [1,3,5,7,9]:
            count={"chat":0,"web":0}
            with gzip.open(ROOT/f"parts/p{i:02}.tsv.gz","rt") as f:
                for line in f:
                    uid,ctx,key,gold,*words=line.rstrip("\n").split("\t")
                    if not uid.startswith(("chat/","web/")) or not ctx or not 2<=len(gold)<=6: continue
                    src=uid.split("/")[0]
                    if count[src]>=(7200 if src=="chat" else 4800) or rng.random()>.04: continue
                    negatives=[w for w in words if w!=gold and len(w)==len(gold)]
                    if not negatives: continue
                    other=negatives[0] if rng.random()<.85 else rng.choice(negatives[:3])
                    choices=[gold,other]
                    rng.shuffle(choices)
                    print(json.dumps([ctx,*choices,choices.index(gold)],ensure_ascii=False),file=out)
                    count[src]+=1
                    if sum(count.values())>=12000: break
            print("train",i,count,flush=True)
    # The previous models disagree on these validation choices. No training uses these.
    valid=ROOT/"bench/valid.jsonl"
    sha=hashlib.sha256(valid.read_bytes()).hexdigest()
    scores=[]
    for name in ("ms","qp"):
        with np.load(ROOT/f"results/{name}-valid.npz") as f:
            assert str(f["sha"])==sha
            scores.append(f["scores"].argmax(1))
    count=0
    with (dest/"probes.jsonl").open("x") as out:
        for i,line in enumerate(valid.open()):
            a,b=scores[0][i],scores[1][i]
            if a==b: continue
            t=json.loads(line)
            opts=[t["choices"][a],t["choices"][b]]
            if not t["context"] or len(opts[0])!=len(opts[1]) or t["target"] not in opts: continue
            print(json.dumps([t["context"],*opts,opts.index(t["target"])],ensure_ascii=False),file=out)
            count+=1
    print("disagreements",count)


if __name__=="__main__": main()
