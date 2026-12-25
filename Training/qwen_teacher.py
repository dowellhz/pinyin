"""Offline Qwen teacher. Compare conditional log-likelihoods at equal Han length."""
import hashlib
import json
import os
from pathlib import Path
import time

os.environ["HF_HUB_OFFLINE"]="1"
os.environ["TOKENIZERS_PARALLELISM"]="false"
import numpy as np
import torch
from fetch_qwen import ROOT, REV, valid
from train import require_idle


def verify():
    index=json.loads((ROOT/"index.json").read_text())
    if index["sha"]!=REV: raise ValueError("Teacher revision")
    files=[info for info in index["siblings"] if info["rfilename"].endswith((".json",".safetensors"))]
    if len([f for f in files if f["rfilename"].endswith(".safetensors")])!=5: raise ValueError("Bad manifest")
    for info in files:
        if not valid(ROOT/info["rfilename"],info): raise ValueError(info["rfilename"])


def encode(tok,rows):
    strings=list(dict.fromkeys(s for r in rows for s in r[:3]))
    tokens={}
    for i in range(0,len(strings),4000):
        chunk=strings[i:i+4000]
        tokens.update(zip(chunk,tok(chunk,add_special_tokens=False)["input_ids"],strict=True))
    data=[]
    for i,(ctx,a,b,_) in enumerate(rows):
        if len(a)!=len(b): raise ValueError("Mismatched lengths")
        left=[tok.eos_token_id]+tokens[ctx]
        for j,w in enumerate((a,b)):
            if not tokens[w]: raise ValueError("Empty candidate")
            data.append((left+tokens[w],len(left),2*i+j))
    data.sort(key=lambda r:len(r[0]))
    return data


@torch.inference_mode()
def infer(model,tok,rows):
    data=encode(tok,rows)
    scores=np.zeros(len(data),np.float32)
    start=time.monotonic()
    i=0
    while i<len(data):
        stop=min(i+320,len(data))
        while (stop-i)*len(data[stop-1][0])>2048: stop-=1
        if stop<=i: raise ValueError("Oversize teacher context")
        batch=data[i:stop]
        ids=np.zeros((len(batch),len(batch[-1][0])),np.int64)
        row=[]
        pos=[]
        index=[]
        for j,(seq,left,idx) in enumerate(batch):
            ids[j,:len(seq)]=seq
            row.extend([j]*(len(seq)-left))
            pos.extend(range(left-1,len(seq)-1))
            index.append(idx)
        x=torch.from_numpy(ids).cuda()
        r=torch.tensor(row,device="cuda")
        t=torch.tensor(pos,device="cuda")
        # Right padding cannot influence an earlier position of a causal LM.
        hidden=model.model(input_ids=x,use_cache=False).last_hidden_state
        logits=model.lm_head(hidden[r,t])
        lp=-torch.nn.functional.cross_entropy(logits.float(),x[r,t+1],reduction="none")
        if not torch.isfinite(lp).all(): raise ValueError("Nonfinite teacher scores")
        s=torch.zeros(len(batch),device="cuda").scatter_add_(0,r,lp)
        scores[index]=s.cpu().numpy()
        del hidden,logits
        if stop//10000!=i//10000 or stop==len(data):
            print("candidates",stop,"of",len(data),"seconds",round(time.monotonic()-start,1),
                  "peak_MiB",torch.cuda.max_memory_allocated()//1048576,flush=True)
        i=stop
    return scores.reshape(-1,2)


def main():
    from transformers import AutoModelForCausalLM,AutoTokenizer
    verify()
    require_idle()
    tok=AutoTokenizer.from_pretrained(ROOT,local_files_only=True,trust_remote_code=False)
    model=AutoModelForCausalLM.from_pretrained(ROOT,local_files_only=True,trust_remote_code=False,
            dtype=torch.bfloat16,use_safetensors=True,attn_implementation="sdpa").cuda().eval()
    print("loaded",REV,sum(p.numel() for p in model.parameters()))
    examples=[["病毒发生了","变异","编译",0],["程序需要重新","变异","编译",1]]
    print("diagnostic",infer(model,tok,examples).tolist())
    for name in ("probes","pairs"):
        p=Path(name+".jsonl")
        rows=[json.loads(line) for line in p.read_text().splitlines()]
        pred=infer(model,tok,rows)
        gold=np.array([r[3] for r in rows])
        print(name,"top1",int((pred.argmax(1)==gold).sum()),len(rows),"first_correct",int((gold==0).sum()))
        np.savez(name+".npz",scores=pred,sha=hashlib.sha256(p.read_bytes()).hexdigest(),revision=REV)


if __name__=="__main__": main()
