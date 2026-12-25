"""Download one additional pinned, checksummed public Mandarin training shard."""
from __future__ import annotations
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import hashlib
import os
import subprocess

URL="https://huggingface.co/datasets/HuggingFaceFW/fineweb-2/resolve/af9c13333eb981300149d5ca60a8e9d659b276b9/data/cmn_Hani/train/000_00001.parquet?download=true"
SIZE=4840805550
HASH="1829410bee959d64fee8c34efd3e741f22c368cfe62aaa7a971a56afabe1d92f"
DEST=Path("build/qp-train/sources/web-second.parquet")


def checksum(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f,"sha256").hexdigest()


def main():
    if DEST.exists():
        if checksum(DEST)!=HASH: raise ValueError("Bad existing checksum")
        return
    step=128*1024**2
    tmp=DEST.with_suffix(".partial")
    where=tmp.stat().st_size if tmp.exists() else 0
    if where!=SIZE and where%step: raise ValueError("Incomplete range at end of temporary file")
    def get(start):
        n=min(step,SIZE-start)
        p=DEST.with_suffix(f".piece-{start}")
        if p.exists() and p.stat().st_size==n: return p
        subprocess.run(["curl","--proto","=https","--proto-redir","=https","-fsSL",
                        "--range",f"{start}-{start+n-1}","--max-filesize",str(n),
                        "--retry","3","--connect-timeout","15","--max-time","300",URL,"-o",p],check=True)
        if p.stat().st_size!=n: raise ValueError("Incomplete HTTP range")
        return p
    with ThreadPoolExecutor(3) as pool, tmp.open("ab") as f:
        for p in pool.map(get,range(where,SIZE,step)):
            with p.open("rb") as src:
                while block:=src.read(1024*1024): f.write(block)
            f.flush()
            os.fsync(f.fileno())
            p.unlink()
            print(f.tell(),SIZE,flush=True)
    if tmp.stat().st_size!=SIZE or checksum(tmp)!=HASH: raise ValueError("Checksum failure")
    tmp.rename(DEST)
    print("verified",HASH,flush=True)


if __name__=="__main__": main()
