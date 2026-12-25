"""Download only data files of a pinned public teacher. Verify every blob."""
import concurrent.futures as futures
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import threading
import time

ROOT=Path("qwen")
REV="49e3418fbbbca6ecbdf9608b4d22e5a407081db4"
BASE="https://huggingface.co/Qwen/Qwen3-8B-Base/"
STEP=128*1024**2
start=time.monotonic()
counter=0
lock=threading.Lock()


def curl(url,*args):
    return subprocess.run(["curl","--proto","=https","--proto-redir","=https","-fLsS",
           "--retry","3","--connect-timeout","25","--max-time","420",*args,url],check=True)


def part(spec):
    global counter
    name,offset,n=spec
    path=ROOT/name
    tmp=ROOT/f"{name}.{offset}.part"
    mark=ROOT/f"{name}.{offset}.ok"
    if mark.exists() and path.with_suffix(".download").exists(): return
    url=BASE+"resolve/"+REV+"/"+name+"?download=true"
    for i in range(3):
        try:
            curl(url,"--range",f"{offset}-{offset+n-1}","--max-filesize",str(max(n,16384)),"-o",str(tmp))
            if tmp.stat().st_size==n: break
        except subprocess.CalledProcessError:
            if i==2: raise
        time.sleep(3)
    if tmp.stat().st_size!=n: raise ValueError(name)
    with path.with_suffix(".download").open("r+b") as f,tmp.open("rb") as g:
        f.seek(offset)
        shutil.copyfileobj(g,f,1024**2)
    tmp.unlink()
    mark.touch()
    with lock:
        counter+=n
        print(name,offset,counter,round(counter/(time.monotonic()-start)/1e6,1),"MB/s",flush=True)


def valid(p,info):
    if not p.exists() or p.stat().st_size!=info["size"]: return False
    if "lfs" in info:
        with p.open("rb") as f: return hashlib.file_digest(f,"sha256").hexdigest()==info["lfs"]["sha256"]
    return hashlib.sha1(f'blob {info["size"]}\0'.encode()+p.read_bytes()).hexdigest()==info["blobId"]


def main():
    ROOT.mkdir(exist_ok=True)
    manifest=ROOT/"index.json"
    if not manifest.exists(): curl(BASE.replace(".co/",".co/api/models/")+"revision/"+REV+"?blobs=true","-o",str(manifest))
    index=json.loads(manifest.read_text())
    assert index["sha"]==REV
    pending=[]
    jobs=[]
    names={"config.json","tokenizer.json","tokenizer_config.json","model.safetensors.index.json",
           "generation_config.json","README.md"}|{f"model-{i:05}-of-00005.safetensors" for i in range(1,6)}
    for info in index["siblings"]:
        name=info["rfilename"]
        if name not in names: continue
        names.remove(name)
        p=ROOT/name
        if valid(p,info): continue
        pending.append((p,info))
        with p.with_suffix(".download").open("ab") as f: f.truncate(info["size"])
        for offset in range(0,info["size"],STEP):
            jobs.append((name,offset,min(STEP,info["size"]-offset)))
    if names: raise ValueError(names)
    with futures.ThreadPoolExecutor(16) as pool:
        results=[pool.submit(part,job) for job in jobs]
    for result in results: result.result()
    for p,info in pending:
        tmp=p.with_suffix(".download")
        if not valid(tmp,info): raise ValueError(p)
        tmp.replace(p)
    print("verified",REV)


if __name__=="__main__": main()
