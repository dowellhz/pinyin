"""Short, context-free natural inputs for diagnosing sentence boundary errors only."""
from __future__ import annotations
from .data import *
from .preprocess import filter_set


def generate():
    path=OUT/"short-dev.jsonl"
    if path.exists(): raise FileExistsError(path)
    _,docs,texts=filter_set()
    for k in ("strict","strict-dev"):
        for r in rows(OUT/(k+".jsonl")):
            texts.add(r["context"]+r["target"])
            docs.add(r["id"].rsplit("/",1)[0])
    for line in (ROOT/"Tests/RankingCases.tsv").read_text().splitlines():
        if line and not line.startswith("#"):
            texts.add(line.split("\t")[-1])
    clean=re.compile("[一-鿿]{3,4}")
    rng=random.Random(615047)
    result=[]
    for src,(start,end) in SOURCES.items():
        chosen={}
        for sid,raw in documents(src,start,end):
            doc=src+"/"+sid
            if doc in docs: continue
            parts=[t.replace(" ","") for t in json.loads(raw)] if src=="chat" else [raw]
            options=[]
            for part in parts:
                for frag in CUT.split(part):
                    word=frag.strip(" “”“”‘’（）《》")
                    if clean.fullmatch(word) and not PERSONAL.search(word) and not NOISE.search(word):
                        options.append(word)
            rng.shuffle(options)
            for word in options:
                t=CONVERT.convert(word)
                if t in texts or not clean.fullmatch(t) or any(k in t for k in PRIVATE): continue
                k="".join(pinyin(t))
                if not re.fullmatch("[a-z]{1,63}",k): continue
                texts.add(t)
                chosen[t]=dict(id=doc+"/short",context="",target=t,keys=k)
                break
            if len(chosen)>=20000: break
        print("available",src,len(chosen),flush=True)
        result.extend(rng.sample(list(chosen.values()),min(len(chosen),10000)))
    rng.shuffle(result)
    dump(path,result)
    save(OUT/"short-dev.json",dict(sha=sha(path),n=len(result)))
    print("diagnostic only",len(result),sha(path))


if __name__=="__main__": generate()
