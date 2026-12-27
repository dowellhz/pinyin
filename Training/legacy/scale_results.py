"""Report matched comparisons and paired per-example uncertainty on held-out data."""
import json
from pathlib import Path
import sys

import numpy as np
from compare import load, RANK_COST


def delta(h1,h0):
    diff=h1.astype(float)-h0
    radius=1.96*diff.std(ddof=1)/len(diff)**.5
    return dict(wins=int(sum(diff>0)),losses=int(sum(diff<0)),
                points=float(100*diff.mean()),
                ci95=[float(100*(diff.mean()+r)) for r in (-radius,radius)])


def main(root,data):
    variants=json.loads((root/"variants.json").read_text())
    selected=json.loads((root/"selected.json").read_text())
    calibration=json.loads((root/"calibration.json").read_text())
    manifest=json.loads((data/"manifest.json").read_text())
    gold,groups,graphs,scores=load(root,data,"test")
    assert graphs==calibration["graphs"]
    w=calibration["weights"]
    hits={"engine":gold==0,"ms":(scores["ms"]-w["ms"]*RANK_COST).argmax(1)==gold,
          "blend":(scores["ms"]+calibration["alpha"]*scores["qp"]-w["blend"]*RANK_COST).argmax(1)==gold}
    for name,meta in variants.items():
        path=root/(("qp" if meta==selected else name)+"-test.npz")
        with np.load(path,allow_pickle=False) as f:
            assert str(f["sha"])==manifest["files"]["test.jsonl"]
            assert str(f["graph"])==meta["sha256"]
            s=f["scores"]
            assert np.array_equal(np.isfinite(s),np.isfinite(scores["ms"]))
            assert np.isneginf(s[~np.isfinite(s)]).all()
            hits[name]=(s-meta["weight"]*RANK_COST).argmax(1)==gold
    results={}
    for key,idx in [("all",gold>=-1),("chat",groups=="chat"),("web",groups=="web")]:
        metrics={name:dict(correct=int(h[idx].sum()),rate=float(h[idx].mean()*100))
                 for name,h in hits.items()}
        comparisons={}
        for a,b in [("main-2","control-2"),("main-5","control-5"),("main-10","main-5"),
                    ("main-10","previous"),("main-10","ms"),("blend","ms")]:
            comparisons[a+"_"+b]=delta(hits[a][idx],hits[b][idx])
        results[key]=dict(total=int(idx.sum()),recalled=int((gold[idx]>=0).sum()),
                          top1=metrics,deltas=comparisons)
        print(key,{name:round(obj["rate"],2) for name,obj in metrics.items()})
    (root/"scaling.json").write_text(json.dumps(results,indent=2)+"\n")


if __name__=="__main__": main(Path(sys.argv[1]),Path(sys.argv[2]))
