"""Verify and import gzip-compressed int16 candidate records from the Mac."""
from pathlib import Path
import argparse
import gzip
import json
import numpy as np

if __package__:
    from .pack_rank import SIZE, digest
else:
    from pack_rank import SIZE, digest


def load(folder,part):
    payload=folder/(part+".npy.gz")
    meta=json.loads((folder/(part+".meta.json")).read_text())
    if digest(payload)!=meta["sha_gz"] or digest("vocab.json")!=meta["vocab"]:
        raise ValueError("Data checksum mismatch")
    with gzip.open(payload,"rb") as f:
        table=np.frombuffer(f.read(),dtype="<i2").reshape(-1,SIZE)
    if (len(table)!=meta["rows"] or table.min()<0 or table.max()>=12288 or (table[:,2]!=1).any()
        or (table[:,0]>=table[:,1]).any() or table[:,1].max()>8):
        raise ValueError("Invalid short training records")
    path=folder/(part+".npy")
    if path.exists(): raise FileExistsError(path)
    np.save(path,table,allow_pickle=False)
    meta["sha"]=digest(path)
    (folder/(part+".json")).write_text(json.dumps(meta))
    print(path,meta["rows"],meta["sha"])


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("dir",type=Path)
    p.add_argument("--part",default="p11",choices=["p11","p12","p13"])
    a=p.parse_args()
    load(a.dir,a.part)
