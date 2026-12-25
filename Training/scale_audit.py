"""Check the finished training set and prepare a fresh natural-text holdout."""

from collections import Counter,defaultdict
import gzip
import hashlib
import json
import shutil

from assemble import identity, PARTS
from local_names import entries
from scale_data import OLD, OUT, number, exclusions, digest


def main():
    dest=OUT/"bench"
    dest.mkdir(exist_ok=True)
    banned,held,docs=exclusions()
    names=entries()
    private={k for _,k in names}
    for name,k in names:
        held.add(k)
        banned.add(name)
    candidates={}
    newdocs=set()
    newkeys=set()
    for group in ["newchat","newweb"]:
        assert (OUT/group/"complete.json").exists()
        with (OUT/group/"test.tsv").open() as f:
            for line in f:
                uid,ctx,k,t,*words=line.rstrip("\n").split("\t")
                doc=uid.rsplit("/",1)[0]
                h=number(ctx+t)
                if k in held or t in banned or doc in docs or h in candidates or doc in newdocs: continue
                assert number("keys/"+k)%100<10
                candidates[h]=dict(id=uid,context=ctx,keys=k,target=t,choices=words)
                newdocs.add(doc)
                newkeys.add(k)
    for line in (OLD/"train.jsonl").open():
        r=json.loads(line)
        assert r["keys"] not in newkeys
        assert r["id"].rsplit("/",1)[0] not in newdocs
        candidates.pop(number(r["context"]+r["target"]),None)
    seen=set()
    aggregate=Counter()
    files={}
    totals=Counter()
    private_counts=Counter()
    held={k.encode() for k in (held|newkeys)-{None} if k}
    docs={s.encode() for s in docs|newdocs}
    for n in range(1,11):
        path=PARTS/f"p{n:02}.tsv.gz"
        info=json.loads((PARTS/f"p{n:02}.json").read_text())
        assert digest(path)==info["sha256"]
        files[path.name]=info["sha256"]
        counts=Counter()
        contrast=defaultdict(set)
        # The shard writer orders records by category. Check actual records independently.
        with gzip.open(path) as f:
            for cat,limit in info["counts"].items():
                for _ in range(limit):
                    line=next(f)
                    uid,ctx,key,target,*choices=line.rstrip(b"\n").split(b"\t")
                    origin=uid.partition(b"/")[0].decode()
                    assert origin in {"private":["private"],"entity":["person","place"],
                        "contrast":["chat"],"chat":["chat"],"term":["term"],
                        "web":["web"],"domain":["web"]}[cat]
                    assert uid.rsplit(b"/",1)[0] not in docs
                    if origin=="private":
                        assert (target.decode(),key.decode()) in names
                        private_counts[target]+=1
                    else:
                        assert key not in held
                    assert 2<=len(choices)<=8 and target in choices
                    h=identity(line)
                    assert h not in seen
                    seen.add(h)
                    candidates.pop(h,None)
                    if cat=="contrast": contrast[key].add(target)
                    counts[cat]+=1
                    totals[origin]+=1
            assert f.read(1)==b"" and min(map(len,contrast.values()))>=2
        assert sum(counts.values())==1000000
        aggregate.update(counts)
        print("verified",n,len(seen),len(candidates),flush=True)
    assert all(private_counts[w.encode()]==30 for w,k in names)
    by_source=Counter()
    with (dest/"test.jsonl.tmp").open("w") as f:
        for row in candidates.values():
            src=row["id"].split("/")[0]
            if by_source[src]>=10000: continue
            print(json.dumps(row,ensure_ascii=False,separators=(",",":")),file=f)
            by_source[src]+=1
    assert dict(by_source)==dict(chat=10000,web=10000)
    (dest/"test.jsonl.tmp").replace(dest/"test.jsonl")
    shutil.copyfile(OLD/"valid.jsonl",dest/"valid.jsonl")
    for p in (dest/"valid.jsonl",dest/"test.jsonl",PARTS/"tokens.json"):
        files[p.name]=digest(p)
    manifest=dict(files=files,counts=aggregate,origin=totals,unique=len(seen),
                  private_entries=len(names),test=by_source,dictionary=digest(OLD/"words.bin"))
    (dest/"manifest.json").write_text(json.dumps(manifest,indent=2)+"\n")
    print(aggregate,totals,by_source)


if __name__=="__main__": main()
