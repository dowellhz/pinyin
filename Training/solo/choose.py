"""Apply the pre-declared, validation-only selection rule for the Mac model."""
from __future__ import annotations

import argparse
from pathlib import Path
import subprocess

from .measure import ROOT, BINARY, DEV, LIB, read, save, sha, paths, signature, LIMIT_MS, LIMIT_RATIO

SETS=("valid","strict-dev","hom-dev")
TIE_PP=.05


def preferred(stats):
    eligible={k:v for k,v in stats.items() if v["passed"] and v["fast"]}
    if not eligible: raise ValueError("No eligible model")
    best=max(v["mean_pp"] for v in eligible.values())
    close=[k for k,v in eligible.items() if v["mean_pp"]+TIE_PP>=best-1.e-10]
    return min(close,key=lambda k:(eligible[k]["mib"],-eligible[k]["mean_pp"],k))


def compare(folder,passed):
    mem=read(folder/"memory.json")
    models=mem["models"]
    native={name for name,s in models.items() if "lm.qpc" in s}
    if "ms" not in models or not set(passed).issubset(native):
        raise ValueError("Expected reference and native runs")
    sets={}
    evidence={}
    for key in SETS:
        p=folder/(key+".json")
        run=read(p)
        if (run["sha"]!=sha(DEV[key]) or run["models"]!=models or run["binary"]!=sha(BINARY) or
            run["library"]!=sha(LIB) or run["limit"] is not None or run["repeats"]!=1):
            raise ValueError("Incomparable validation run")
        sets[key]=run["counts"]["all"]
        evidence[key]=sha(p)
    limit=min(LIMIT_MS,LIMIT_RATIO*sets["valid"]["models"]["ms"]["p95"])
    stats={}
    for name in sorted(native):
        pp={k:100*d["models"][name]["top1"]/d["rows"] for k,d in sets.items()}
        ms=sets["valid"]["models"][name]["p95"]
        stats[name]=dict(pp=pp,mean_pp=sum(pp.values())/len(SETS),mib=mem["medians"][name],
                         p95=ms,fast=ms<=limit,passed=name in passed)
        print(name,*[round(z,4) for z in (*pp.values(),stats[name]["mean_pp"],ms,mem["medians"][name])],
              "eligible" if stats[name]["fast"] and stats[name]["passed"] else "excluded")
    result=preferred(stats)
    print("primary",result)
    return dict(models=models,primary=result,stats=stats,validation=evidence,
                limit_p95=limit,tie_pp=TIE_PP,selection=sha(ROOT/"selection.md"))


def app_proof(names,models):
    """Check actual app behavior again before trusting any eligibility flag."""
    script=Path(__file__).with_name("check.sh")
    files=[script,Path("Tests/SmartTests.m"),Path("Tests/RankingCases.tsv"),
           Path("Sources/SmartRanker.mm"),Path("Sources/CandidateTree.hpp"),
           Path("Sources/NativeRanker.hpp"),Path("Sources/Candidate.m"),Path("Sources/Engine.m"),Path("Sources/Session.m")]
    proof={p.name:sha(p) for p in files}
    reports={}
    for name in sorted(set(names)):
        run=subprocess.run(["bash",script,models[name]],text=True,check=True,capture_output=True)
        lines=run.stdout.splitlines()
        if not any(line.startswith("Smart ranking, client isolation and personalization OK") for line in lines):
            raise ValueError("No app test confirmation for "+name)
        reports[name]=[s for s in lines if s.startswith(("Top 1 ","Smart ranking,"))]
        print(name,*reports[name],flush=True)
    if proof!={p.name:sha(p) for p in files}: raise ValueError("Application checks changed")
    return dict(sources=proof,reports=reports)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("folder")
    p.add_argument("--passed",nargs="+",required=True,help="Native models that passed application tests")
    p.add_argument("--record",action="store_true")
    p.add_argument("--models",nargs="+",help="Validation aliases and exports to verify before recording")
    a=p.parse_args()
    info=compare(ROOT/a.folder,a.passed)
    if a.record:
        from .lineage import trace
        dest=ROOT/"selection.json"
        if dest.exists(): raise FileExistsError(dest)
        models=dict(paths(key) for key in a.models or [])
        if signature(models)!=info["models"]: raise ValueError("Supply all matching --models before recording")
        info["lineage"]=trace(ROOT,models)
        info["application"]=app_proof(a.passed,models)
        if signature(models)!=info["models"]: raise ValueError("Model changed during verification")
        save(dest,info)
