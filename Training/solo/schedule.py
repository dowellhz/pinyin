"""Snapshot epoch input manifests so both model sizes receive identical training batches."""
from pathlib import Path
import argparse
import json

if __package__:
    from .training import checkpoint,digest
else:
    from training import checkpoint,digest


def write(root):
    cfg=checkpoint(root/"progress.pt")
    if cfg["total"]<cfg["args"]["budget"]: raise ValueError("Incomplete training")
    path=root/"schedule.json"
    path.write_text(json.dumps(cfg["orders"]))
    print(digest(path),cfg["total"],cfg["step"],cfg["chars"],flush=True)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("folder",type=Path)
    write(p.parse_args().folder)
