"""Resume slow large HTTP ranges in small chunks without discarding partial bytes."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
import subprocess
import time

from fetch_qwen import ROOT,STEP,REV,BASE,valid


def retrieve(job):
    p,start,end=job
    mark=ROOT/f"{p.name}.{start}.{end}.saved"
    if mark.exists(): return
    url=BASE+"resolve/"+REV+"/"+p.name+"?download=true"
    for attempt in range(5):
        proc=subprocess.run(["curl","--proto","=https","--proto-redir","=https","-fLsS",
                     "--range",f"{start}-{end-1}","--connect-timeout","20","--max-time","150",
                     "--max-filesize",str(max(16384,end-start)),url],stdout=subprocess.PIPE)
        if proc.returncode==0 and len(proc.stdout)==end-start: break
        time.sleep(2+attempt)
    else: raise RuntimeError(job)
    with p.with_suffix(".download").open("r+b") as f:
        f.seek(start)
        f.write(proc.stdout)
    mark.touch()
    print(p.name,start,end,flush=True)


def main():
    manifest=json.loads((ROOT/"index.json").read_text())
    assert manifest["sha"]==REV
    pending=[]
    jobs=[]
    for info in manifest["siblings"]:
        p=ROOT/info["rfilename"]
        if p.suffix not in (".json",".safetensors",".md"): continue
        if valid(p,info): continue
        tmp=p.with_suffix(".download")
        if not tmp.exists():
            with tmp.open("xb") as f: f.truncate(info["size"])
        if tmp.stat().st_size!=info["size"]: raise ValueError(tmp)
        pending.append((p,info))
        with tmp.open("r+b") as f:
            for off in range(0,info["size"],STEP):
                end=min(info["size"],off+STEP)
                partial=ROOT/f"{p.name}.{off}.part"
                if (ROOT/f"{p.name}.{off}.ok").exists(): continue
                if partial.exists() and 0<partial.stat().st_size<=end-off:
                    f.seek(off)
                    b=partial.read_bytes()
                    f.write(b)
                    off+=len(b)
                while off<end:
                    stop=min(end,off+16*1024**2)
                    jobs.append((p,off,stop))
                    off=stop
    print("remaining bytes",sum(e-s for _,s,e in jobs),"pieces",len(jobs),flush=True)
    with ThreadPoolExecutor(16) as pool:
        results=[pool.submit(retrieve,job) for job in jobs]
    for task in results: task.result()
    for p,info in pending:
        tmp=p.with_suffix(".download")
        if not valid(tmp,info): raise ValueError(p)
        tmp.replace(p)
        print("verified file",p.name,flush=True)
    print("verified",REV)


if __name__=="__main__": main()
