"""Reserve new documents and spellings for final CPU comparisons, before tuning."""
import gzip
import json
from collections import Counter
from assemble import identity, PARTS
from scale_data import number, OUT, OLD, exclusions, digest
from local_names import entries


def main():
    forbidden,keys,docs=exclusions()
    for w,k in entries():
        forbidden.add(w)
        keys.add(k)
    for file in ("newchat","newweb"):
        for line in (OUT/file/"test.tsv").open():
            uid,ctx,k,t,*_=line.rstrip("\n").split("\t")
            docs.add(uid.rsplit("/",1)[0])
            keys.add(k)
            forbidden.add(ctx+t)
    raw={}
    used=set()
    for file in ("finalchat","finalweb"):
        assert (OUT/file/"complete.json").exists()
        for line in (OUT/file/"test.tsv").open():
            uid,ctx,k,t,*words=line.rstrip("\n").split("\t")
            doc=uid.rsplit("/",1)[0]
            h=number(ctx+t)
            if doc in docs or doc in used or k in keys or t in forbidden or ctx+t in forbidden or h in raw: continue
            assert number("keys/"+k)%100<10
            used.add(doc)
            raw[h]=dict(id=uid,context=ctx,keys=k,target=t,choices=words)
    for line in (OLD/"train.jsonl").open():
        t=json.loads(line)
        raw.pop(number(t["context"]+t["target"]),None)
    newkeys={r["keys"].encode() for r in raw.values()}
    used={d.encode() for d in used}
    for i in range(1,11):
        with gzip.open(PARTS/f"p{i:02}.tsv.gz") as f:
            for row in f:
                uid,_,k,_=row.split(b"\t",3)
                assert k not in newkeys and uid.rsplit(b"/",1)[0] not in used
                raw.pop(identity(row),None)
    counts=Counter(x["id"].split("/")[0] for x in raw.values())
    limit=min(15000,*counts.values())
    assert len(counts)==2 and limit>=3000
    print(counts,limit)
    counts.clear()
    path=OUT/"bench/final.jsonl"
    with path.open("x") as f:
        for x in raw.values():
            src=x["id"].split("/")[0]
            if counts[src]<limit:
                counts[src]+=1
                print(json.dumps(x,ensure_ascii=False,separators=(",",":")),file=f)
    print(counts,digest(path))


if __name__=="__main__": main()
