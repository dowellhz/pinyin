"""Print or run the production 8M stages on already prepared public-data shards.

No training, downloads or file writes occur unless --execute is supplied.
See Training/MODEL.md for the distinction between data preparation,
the archived schedule and continuing from the published weights.
"""
from __future__ import annotations

import argparse
from pathlib import Path
import shlex
import subprocess
import sys

SCRIPTS = Path(__file__).resolve().parent
WEIGHTS = SCRIPTS.parent / "weights"


def stages():
    return [
        ("base", "train_lm.py", "--size 8m --max-web 34 --seed 917405 --budget 1350000000 "
         "--every 75000000 --batch 12288 --lr .0016 --warmup 20000000 --chat .34 --z .04"),
        ("extend8", "train_lm.py", "--size 8m --extend checkpoints/base/lm-1350m.pt "
         "--seed 624001 --budget 900000000 --every 100000000 --lr .00022 --warmup 10000000"),
        ("avg8", "average.py", "--size 8m"),
        ("fit8", "fit.py", "--source checkpoints/avg8/best.pt "
         "--shards 12 11 1 2 3 4 5 6 7 8 9 10 --steps 27340"),
        ("join8", "fit.py", "--source checkpoints/fit8/best.pt --shards 13 --steps 1200 "
         "--separate --lr .000015 --warmup 80 --keep .1 --kl .3"),
        ("refine8a", "fit.py", "--source checkpoints/join8/best.pt "
         "--seed 821403 --batch 384 --lr .00001 --warmup 500 --steps 28540 "
         "--shards 2 5 9 1 6 10 3 7 4 8 11 12 13 --keep .07 --kl .35 --temperature 1.5 --separate"),
        ("edge8b", "boundary_fit.py", "--source checkpoints/refine8a/best.pt --mode marker "
         "--steps 1024 --batch 1024 --parts 1 --seed 826109 --lr .002 --warmup 50 --every 512"),
        ("edge8f", "boundary_fit.py", "--source checkpoints/edge8b/best.pt --mode all "
         "--steps 6144 --batch 512 --parts 2 3 4 --seed 826109 --lr .000014 --warmup 220 --every 1024 "
         "--replay 3 6 1 --replay-batch 384 --edge-weight .24 --keep .12 --kl .75"),
    ]


def commands(start="base", end="edge8f", original=False):
    plan = stages()
    names = [s[0] for s in plan]
    if names.index(end) < names.index(start):
        raise ValueError("The last stage precedes the first stage")
    for name, script, args in plan[names.index(start):names.index(end)+1]:
        cmd = [sys.executable, "-u", str(SCRIPTS/script), "--train", "--run", name, *shlex.split(args)]
        if original and name in ("base", "extend8"):
            cmd += ["--schedule", str(WEIGHTS/(name+"-schedule.json"))]
        yield name, cmd


def main():
    names = [s[0] for s in stages()]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--execute", type=Path, metavar="DATA_DIR", help="Start GPU work in DATA_DIR")
    parser.add_argument("--original-schedules", action="store_true",
                        help="Enforce the original pretraining shard digests and ordering")
    parser.add_argument("--start", choices=names, default=names[0])
    parser.add_argument("--end", choices=names, default=names[-1])
    args = parser.parse_args()
    plan = list(commands(args.start, args.end, args.original_schedules))
    if args.execute is not None:
        for f in ("vocab.json", "valid.jsonl", "dev.jsonl"):
            if not (args.execute/f).is_file():
                parser.error(f"Missing {f} in working directory")
        for name, _ in plan:
            if (args.execute/"checkpoints"/name).exists():
                parser.error(f"Output for {name} already exists")
    for _, cmd in plan:
        print(shlex.join(cmd), flush=True)
        if args.execute is not None:
            subprocess.run(cmd, cwd=args.execute, check=True)


if __name__ == "__main__":
    main()
