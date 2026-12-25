"""Train the lightweight complementary scorer. No external data or runtime calls."""
import argparse
import json
import math
from pathlib import Path
import time

import numpy as np
import torch
from torch import nn

from experiment import predict, save
from scale_train import Ranker, prepare, checksum, require_idle, OUT

D=80


class Layer(nn.Module):
    def __init__(self,D=80):
        super().__init__()
        self.scale=D**-.5
        self.norm=nn.LayerNorm(D)
        self.qkv=nn.Linear(D,3*D)
        self.proj=nn.Linear(D,D)
        self.ff=nn.Sequential(nn.LayerNorm(D),nn.Linear(D,2*D),nn.GELU(),nn.Linear(2*D,D))

    def forward(self,x,mask):
        q,k,v=self.qkv(self.norm(x)).chunk(3,-1)
        a=torch.matmul(q,k.transpose(-1,-2))*(self.scale)
        y=x+self.proj(torch.matmul(torch.softmax(a+mask,dim=-1),v))
        return y+self.ff(y)


class Small(nn.Module):
    def __init__(self,D=80,depth=3):
        super().__init__()
        self.char=nn.Embedding(8192,D,padding_idx=0)
        self.pos=nn.Embedding(48,D)
        self.kind=nn.Embedding(2,D)
        self.layers=nn.ModuleList([Layer(D) for _ in range(depth)])
        self.norm=nn.LayerNorm(D)
        self.score=nn.Linear(D,1,bias=False)

    def forward(self,ids):
        valid=ids.ne(0)
        mask=(~valid).unsqueeze(1).float()*(-10000.)
        suffix=ids.eq(2).int().cumsum(1)
        x=self.char(ids)+self.pos(torch.arange(ids.shape[1],device=ids.device))+self.kind(suffix)
        for layer in self.layers: x=layer(x,mask)
        w=(suffix*valid).float()
        rep=(x*w.unsqueeze(-1)).sum(1)/w.sum(1,keepdim=True)
        return self.score(self.norm(rep)).flatten()


def batches(widths,seed,size=400):
    rng=np.random.default_rng(seed)
    perm=rng.permutation(len(widths))
    ix=perm[np.argsort(widths[perm],kind="stable")].reshape(-1,size)
    rng.shuffle(ix)
    return zip(widths[ix].max(1).tolist(),torch.from_numpy(ix).cuda().unbind())


def main(args):
    require_idle()
    torch.manual_seed(2031)
    path=OUT/"main-10.pt"
    expected=json.loads((OUT/"selected.json").read_text())
    if checksum(path)!=expected["sha256"]: raise ValueError("Teacher mismatch")
    cp=torch.load(path,map_location="cpu",weights_only=True)
    teacher=Ranker()
    teacher.load_state_dict(cp["model"])
    teacher.cuda().eval()
    small=Small(args.width,args.depth).cuda()
    opt=torch.optim.AdamW(small.parameters(),lr=.001,weight_decay=.01,fused=True)
    print("parameters",sum(p.numel() for p in small.parameters()))
    seen=0
    # Avoid memorizing templates from the more heavily synthetic first shard.
    for n in args.parts:
        t=time.monotonic()
        data,widths,sha=prepare(n,cp["vocab"],"cuda")
        if sha!=cp["shards"][n-1]: raise ValueError("Shard mismatch")
        print(n,"packed",round(time.monotonic()-t,1))
        soft=torch.empty((len(widths),8),device="cuda")
        with torch.no_grad():
            for b in batches(widths,n):
                scores,_=predict(teacher,data,b)
                soft[b[1]]=torch.softmax(scores/2.,dim=1)
        print(n,"teacher",round(time.monotonic()-t,1))
        for epoch in range(args.epochs):
            sumloss=torch.zeros((),device="cuda")
            for j,b in enumerate(batches(widths,33*n+epoch),1):
                factor=min(1.,(seen+400)/65000)*(.55+.45*math.cos(math.pi*seen/(1e6*len(args.parts)*args.epochs)))
                opt.param_groups[0]["lr"]=.001*factor
                opt.zero_grad(set_to_none=True)
                z,y=predict(small,data,b)
                teacherloss=-(soft[b[1]]*torch.log_softmax(z.clamp(min=-1e4)/2,dim=1)).sum(1).mean()
                loss=.3*nn.functional.cross_entropy(z,y)+.7*4*teacherloss
                loss.backward()
                torch.nn.utils.clip_grad_norm_(small.parameters(),1.,error_if_nonfinite=True)
                opt.step()
                sumloss+=loss.detach()
                seen+=len(b[1])
                if j%1250==0:
                    print("seen",seen,"loss",round(sumloss.item()/1250,5),"seconds",round(time.monotonic()-t,1))
                    sumloss.zero_()
        save(dict(vocab=cp["vocab"],model=small.state_dict(),teacher=expected["sha256"],
                  seen=seen,parts=args.parts,epochs=args.epochs,width=args.width,depth=args.depth),OUT/f"{args.name}-{seen}.pt")
        del data,soft


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("--train",action="store_true",required=True)
    p.add_argument("--parts",nargs="+",type=int,default=[2,4,6,8])
    p.add_argument("--epochs",type=int,default=2)
    p.add_argument("--width",type=int,default=80)
    p.add_argument("--depth",type=int,default=3)
    p.add_argument("--name",default="small")
    main(p.parse_args())
