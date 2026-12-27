"""Supplement ordinary chat from v2 and the unused end of the v3 chat pool."""
import json
from scale_data import OUT, OLD, PERSONAL, exclusions
from assemble import identity


def main():
    banned,keys,docs=exclusions()
    path=OUT/"dialog"
    assert (path/"complete.json").exists()
    seen=set()
    for name in ("chat","contrast"):
        with (path/(name+".tsv")).open("rb") as f:
            seen.update(map(identity,f))
    raw=0
    with (OUT/"reserve.tsv").open("xb") as f:
        for line in (OLD/"train.jsonl").open():
            t=json.loads(line)
            uid=t["id"]
            if not uid.startswith("chat/") or int(uid.split("/")[1])>=6400000: continue
            if uid.rsplit("/",1)[0] in docs: continue
            text=t["context"]+t["target"]
            if t["keys"] in keys or text in banned or t["target"] in banned or PERSONAL.search(text): continue
            b=("\t".join([uid+"v2",t["context"],t["keys"],t["target"],*t["choices"]])+"\n").encode()
            if identity(b) in seen: continue
            f.write(b)
            raw+=1
        # Reserve at least 1.75M rows exclusively for the 1.5M contrast subset.
        tail=0
        with (path/"contrast.tsv").open("rb") as c:
            for i,b in enumerate(c):
                if i>=1750000:
                    f.write(b)
                    tail+=1
    print("extra v2",raw,"tail",tail)


if __name__=="__main__": main()
