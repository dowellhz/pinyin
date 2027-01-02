"""Offline, answer-blind replay against frozen, ordered candidate captures."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import subprocess
import tempfile
import time

from Tools.smart import prepare
from .audit import delta, lexicon
from .text_rank import compare, load_tasks, rank, read_outputs

DEV = Path("MobileBench/suite/dev.tsv")
DEFAULT = Path("build/regression/dev")
ENGINES = {"baseline": "字在旧版", "baidu": "百度", "sogou": "搜狗"}
SOURCES = ["Sources/Candidate.m", "Sources/Engine.m", "Sources/English.m", "Sources/Learning.m"]


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def load_reference(folder, bank):
    tasks = {t["id"]: t for t in load_tasks(bank) if not t.get("context")}
    ordered = []
    for line in (folder / "input.tsv").read_text().splitlines():
        key, group, context, spelling, answer = line.split("\t")
        if (group or context or answer or key not in tasks or spelling != tasks[key]["keys"]
                or not 1 <= len(spelling) <= 63 or not spelling.isascii()
                or not spelling.isalpha() or not spelling.islower()):
            raise ValueError("Blind input must contain only matching IDs and lowercase spellings")
        ordered.append(tasks.pop(key))
    if tasks or not ordered:
        raise ValueError("Missing blind requests")
    files = [folder / "input.tsv"]
    engines = {}
    for name, label in ENGINES.items():
        path = folder / (name + ".jsonl")
        files.append(path)
        engines[label] = read_outputs([path])
        if list(engines[label]) != [t["id"] for t in ordered]:
            raise ValueError(f"Wrong order or missing rows in {name}")
    stamps = {p.name: digest(p) for p in files}
    stamps["bank"] = digest(bank)
    return ordered, engines, stamps


def fingerprint():
    files = [*Path("Data").glob("*.tsv"), *Path("Sources").glob("*.h"), *Path("Sources").glob("*.inc"),
             Path("Resources/short.qps"), Path("Resources/pairs.qpl"), Path("Resources/name-scores.json"),
             *Path("Sources").glob("*.hpp"), *Path("Resources/Smart").glob("*"),
             *map(Path, SOURCES), Path("Sources/SmartRanker.mm"), Path("Tools/lexicon.py"),
             Path("Tools/smart.py"), Path("MobileBench/probe.m"), Path(__file__),
             Path(__file__).with_name("text_rank.py"), Path(__file__).with_name("audit.py")]
    return hashlib.sha256("".join(digest(p) for p in sorted(files)).encode()).hexdigest()


def replay(work, requests, mode):
    path = work / (mode + ".jsonl")
    with path.open("w") as out:
        subprocess.run([work / "probe", work, requests, mode, "0"], stdout=out, check=True, timeout=180)
    timing = {}
    if mode == "smart":
        values = sorted(ms for row in path.read_text().splitlines() for ms in json.loads(row)["times"])
        timing = {"keys": len(values), "over6ms": sum(ms > 6 for ms in values),
                  **{f"p{p}_ms": round(values[math.ceil(p*len(values)/100)-1], 3) for p in (50, 95, 99)}}
    return read_outputs([path]), timing


def run(folder, bank, timed):
    tasks, engines, stamps = load_reference(folder, bank)
    ref = json.loads((folder / "frozen.json").read_text())
    if ref["files"] != stamps:
        raise ValueError("题库或参考结果已变化，请重新核对采集记录并另建基线")
    source = fingerprint()
    with tempfile.TemporaryDirectory(dir=folder) as temp:
        work = Path(temp)
        obj = work / "ranker.o"
        prepare(work, obj, offline=True)
        words = work / "Resources/words.bin"
        subprocess.run(["python3", "Tools/lexicon.py", words], check=True)
        subprocess.run(["clang", "-ISources", "-O2", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
                        "-framework", "Foundation", "-framework", "Accelerate", "-lc++", "-lsqlite3", *SOURCES, obj,
                        "MobileBench/probe.m", "-o", work / "probe"], check=True)
        requests = folder / "input.tsv"
        engines["字在新版"], _ = replay(work, requests, "settled")
        timing = {}
        if timed:
            engines["字在连续按键"], timing = replay(work, requests, "smart")
        scores = compare(tasks, engines)
        ranks = [[rank(t["target"], engines[name][t["id"]]) for t in tasks]
                 for name in ("字在旧版", "字在新版")]
        index = words.with_name("short.qps")
        new_words = lexicon(words, {t["target"] for t in tasks}) - set(map(tuple, ref["indexed"]))
        change = delta(tasks, *ranks, new_words)
        report = dict(source=source, inputs=stamps, baseline=ref["label"], scores=scores,
                      paired=change, timing=timing, dictionary_bytes=words.stat().st_size,
                      short_index=digest(index), short_index_bytes=index.stat().st_size,
                      model=digest(work / "Resources/Smart/lm.qpc"), dictionary=digest(words))
        if source != fingerprint() or stamps != load_reference(folder, bank)[2]:
            raise ValueError("回放期间源码或基线发生变化，请重新运行")
        result = work / "report.json"
        result.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
        result.replace(folder / "report.json")
    print("离线候选文本命中     首选  前三  前八  样本")
    for name, score in scores.items():
        print(name, *(score[k] for k in ("top1", "top3", "top8", "n")), sep="\t")
    print("字在首选新增", change["gains"], "退步", change["losses"], "新增整条索引命中", change["new_exact_index"])
    if timing:
        print("逐键压力测试", timing)
    print(folder / "report.json", flush=True)
    return change["pp"] < 0 or scores["字在新版"]["top8"] < scores["字在旧版"]["top8"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--folder", type=Path, default=DEFAULT)
    parser.add_argument("--tasks", type=Path, default=DEV)
    parser.add_argument("--timed", action="store_true")
    parser.add_argument("--watch", action="store_true")
    parser.add_argument("--freeze", type=Path, metavar="BASELINE_WORDS_BIN")
    parser.add_argument("--label", default="baseline")
    args = parser.parse_args()
    os.umask(0o077)
    os.environ["MACOSX_DEPLOYMENT_TARGET"] = "13.0"
    if args.freeze:
        tasks, _, stamps = load_reference(args.folder, args.tasks)
        entries = lexicon(args.freeze, {t["target"] for t in tasks})
        index = args.freeze.with_name("short.qps")
        indexed = sorted({(t["keys"], t["target"]) for t in tasks} & entries)
        with (args.folder / "frozen.json").open("x") as out:
            json.dump(dict(files=stamps, indexed=indexed, label=args.label,
                           short_index=digest(index) if index.is_file() else None,
                           dictionary=digest(args.freeze)), out, ensure_ascii=False)
        return
    if not args.watch:
        raise SystemExit(int(run(args.folder, args.tasks, args.timed)))
    if args.tasks != DEV:
        parser.error("只允许监听开发集")
    last = None
    while True:
        current = fingerprint()
        if current != last:
            try:
                if run(args.folder, args.tasks, args.timed):
                    print("首选或前八命中下降，请检查报告", flush=True)
            except (ValueError, subprocess.SubprocessError) as exc:
                print("回归运行失败", exc, flush=True)
            last = current
        time.sleep(3)


if __name__ == "__main__":
    main()
