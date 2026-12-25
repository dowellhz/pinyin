"""Resume the pinned FineWeb-2 Mandarin shard from the verified v2 prefix."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
from pathlib import Path
import shutil
import subprocess
import sys

URL = "https://huggingface.co/datasets/HuggingFaceFW/fineweb-2/resolve/af9c13333eb981300149d5ca60a8e9d659b276b9/data/cmn_Hani/train/000_00000.parquet?download=true"
SIZE = 4841624662
SHA = "3e43fefabc3ee500f9874655ece1776f96b81568cf33e0a6376835425ce42598"


def digest(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f,'sha256').hexdigest()


def fetch(root):
    prefix = root/'web.prefix'
    dest = root/'web.parquet'
    if dest.exists():
        if digest(dest)!=SHA:
            raise ValueError(dest)
        return
    if digest(prefix)!='d4693e44ff30155a7460f627304f2d9a97aa322596757a62e7493427b2ed094e':
        raise ValueError(prefix)
    chunk = 128*1024**2
    pieces=root/'ranges'
    pieces.mkdir(exist_ok=True)

    def part(offset):
        n=min(chunk,SIZE-offset)
        p=pieces/str(offset)
        if not p.exists() or p.stat().st_size!=n:
            subprocess.run(['curl','--proto','=https','--proto-redir','=https','-fsSL',
                            '--range',f'{offset}-{offset+n-1}','--max-filesize',str(n),
                            '--retry','4','--connect-timeout','20','--max-time','300',
                            URL,'-o',p.with_suffix('.part')],check=True)
            if p.with_suffix('.part').stat().st_size!=n:
                raise ValueError(offset)
            p.with_suffix('.part').replace(p)
        print(offset+n,flush=True)
        return p
    with ThreadPoolExecutor(max_workers=4) as pool:
        paths=list(pool.map(part,range(prefix.stat().st_size,SIZE,chunk)))
    temp=dest.with_suffix('.partial')
    with temp.open('wb') as f:
        for p in [prefix]+paths:
            with p.open('rb') as g:
                shutil.copyfileobj(g,f,2**20)
    if digest(temp)!=SHA:
        raise ValueError("Incorrect shard hash")
    temp.replace(dest)
    print(dest,SHA,flush=True)


if __name__=="__main__":
    fetch(Path(sys.argv[1]))
