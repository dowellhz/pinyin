"""Audit v2 split isolation and training quality without reporting held-out answers."""
import argparse
from collections import Counter
import json
from pathlib import Path
import subprocess

from corpus import SPLITS, digest, number, decode_line
from prepare import excluded, ROOT


def audit(folder, previous):
    meta = json.loads((folder/"manifest.json").read_text())
    for name, sha in meta["files"].items():
        if digest(folder/name)!=sha:
            raise ValueError(f"Changed artifact {name}")
    banned, badkeys = excluded(list(meta["excluded"]))
    for path, sha in meta["excluded"].items():
        if digest(ROOT/path)!=sha:
            raise ValueError("Changed exclusion set")
    if previous:
        for split in ("valid", "test"):
            with (previous/(split+".jsonl")).open() as src:
                for line in src:
                    t=json.loads(line)
                    banned.update((t["target"],t["context"]+t["target"]))
                    badkeys.add(t["keys"])
    docs, keys, texts, ids = {}, {}, set(), set()
    first, ambiguous, repeats, ranks = {}, set(), Counter(), Counter()
    counts, sources = Counter(), Counter()
    examples = {}
    stats = Counter()
    vocab = set(json.loads((folder/"tokens.json").read_text()))
    for split in SPLITS:
        with (folder/(split+".jsonl")).open() as src:
            for line in src:
                t=json.loads(line)
                uid, key, ctx, target, pool = (t[k] for k in ("id","keys","context","target","choices"))
                doc = uid.rsplit("/",1)[0]
                text = ctx+target
                if doc not in docs:
                    stats[split+"_documents"]+=1
                if (uid in ids or text in texts or docs.setdefault(doc,split)!=split
                        or keys.setdefault(key,split)!=split):
                    raise ValueError("Duplicate row, sentence or split overlap")
                if key in badkeys or target in banned or text in banned:
                    raise ValueError("Overlap with prior exclusions")
                if len(set(pool))!=len(pool) or len(pool)>8 or len(ctx)>23:
                    raise ValueError("Invalid pool or context")
                ids.add(uid)
                texts.add(text)
                counts[split]+=1
                sources[split,uid.split("/")[0]]+=1
                if split!="train":
                    continue
                if len(pool)<2 or target not in pool or not vocab.issuperset(ctx+"".join(pool)):
                    raise ValueError("Missing label, no competitor or unknown token")
                ranks[pool.index(target)+1]+=1
                if ctx:
                    stats["with_context"]+=1
                    if first.setdefault(key,target)!=target:
                        ambiguous.add(key)
                    repeats[key]+=1
                if number(uid)%500==0:
                    examples[key]=pool
    if counts!=meta["total"] or any(n!=meta["counts"][s][k] for (k,s),n in sources.items()):
        raise ValueError("Split totals do not match manifest")
    with (folder/"credits.tsv").open() as src:
        for line in src:
            uid,source,sid = line.rstrip("\n").split("\t")
            if uid.rsplit("/",1)[0]!=f"{source}/{sid}":
                raise ValueError("Invalid provenance")
            ids.remove(uid)
    if ids:
        raise ValueError("Missing provenance")
    if digest(folder/"words.bin")!=meta["dictionary"]:
        raise ValueError("Changed dictionary")
    result=subprocess.run([folder/"pool",folder/"words.bin"],text=True,check=True,
                          input="".join(k+"\n" for k in examples),capture_output=True)
    for key,line in zip(examples,result.stdout.splitlines(),strict=True):
        if decode_line(key,line)!=examples[key]:
            raise ValueError("Candidate replay mismatch")
    stats.update(dict(ambiguous_spellings=len(ambiguous),
                      context_rows_with_alternative_targets=sum(repeats[k] for k in ambiguous),
                      distinct_train_keys=sum(v=="train" for v in keys.values()),
                      replayed_pools=len(examples)))
    return dict(verified=counts,train_engine_ranks=dict(sorted(ranks.items())),**stats)


if __name__=="__main__":
    parser=argparse.ArgumentParser()
    parser.add_argument("folder",type=Path)
    parser.add_argument("--previous",type=Path)
    args=parser.parse_args()
    print(json.dumps(audit(args.folder.resolve(),args.previous),indent=2))
