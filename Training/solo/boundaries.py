"""Compare the existing decoder with dictionary protection for a split last word."""
from __future__ import annotations
from collections import Counter
from .sentences import validation, fixed, ROOT, DEV, rows


def compare(name,items):
    counts=Counter()
    details=Counter()
    for r,before,after in zip(items,rows(ROOT/"routing-before"/(name+".jsonl")),
                               rows(ROOT/"routing-break"/(name+".jsonl")),strict=True):
        if before["out"][:1]==after["out"][:1]: continue
        good=[r["target"]]
        delta=int(after["out"][:1]==good)-int(before["out"][:1]==good)
        text=before["out"][0]
        same_prefix=text.startswith(before["base"][0][:before["cut"]])
        key=(min(3,before["cut"]),same_prefix)
        details[key,delta]+=1
        for group,enabled in (
                ("all",True),
                ("short",len(text)<=4),
                ("two_prefix",before["cut"]<=2),
                ("same",same_prefix),
                ("same_short",same_prefix and len(text)<=4),
                ("same_two",same_prefix and before["cut"]<=2)):
            if enabled: counts[group,delta]+=1
    print(name,{key:[counts[key,d] for d in (1,-1,0)] for key in sorted({k for k,d in counts})})
    print("by prefix",sorted(details.items()))


if __name__=="__main__":
    compare("short-dev",rows(ROOT/"short-dev.jsonl"))
    compare("sent-dev",validation())
    compare("strict-dev",rows(DEV["strict-dev"]))
    compare("cases",fixed())
