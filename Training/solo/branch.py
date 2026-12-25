"""Vectorized causal ranking. Batch in trees without cross-candidate attention."""
from __future__ import annotations
from pathlib import Path
import json

import numpy as np
import torch

if __package__:
    from .model import LM, Z
    from .pack_rank import START, SIZE, SLOTS, CTX, WIDTH, record, digest
    from .training import fields, dense
else:
    from model import LM, Z
    from pack_rank import START, SIZE, SLOTS, CTX, WIDTH, record, digest
    from training import fields, dense


def shape(table):
    lengths=table[:,4:START].astype(np.int32)
    nodes=table[:,2]+np.maximum(lengths-1,0).sum(1)
    return nodes,table[:,3]


def make_tree(batch, n, width):
    """A shared left context followed by one causal chain per alternative."""
    batch=batch.int()
    b=len(batch)
    device=batch.device
    ct=batch[:,2:3]
    lengths=batch[:,4:START]
    words=batch[:,START+CTX:].view(b,SLOTS,WIDTH)
    count=(lengths-1).clamp(min=0)
    ends=ct+count.cumsum(1,dtype=torch.int32)
    begins=ends-count
    index=torch.arange(n,device=device,dtype=torch.int32)[None,:]
    group=(index[:,None,:]>=ends[:,:,None]).sum(1,dtype=torch.int32)
    left=index<ct
    begin=begins.gather(1,group.clamp(max=SLOTS-1).long())
    offset=index-begin
    # Each non-context row reads the prefixes of its own word. Ignore padded leaves.
    src=(group*WIDTH+offset).clamp(0,SLOTS*WIDTH-1)
    active=words.flatten(1).gather(1,src.long())
    nodes=torch.where(left,batch[:,START:START+CTX][:,:n] if n<=CTX else
                      batch[:,START:START+CTX].gather(1,index.clamp(max=CTX-1).long().expand(b,-1)),active)
    positions=torch.where(left,index,ct+offset)
    share=(group[:,:,None]==group[:,None,:]) | left[:,None,:]
    visible=share.tril()[:,None,:,:]
    j=torch.arange(width,device=device,dtype=torch.int32)[None,None,:]
    full=(j<lengths[:,:,None])
    steps=torch.where(j==0,ct[:,:,None]-1,begins[:,:,None]+j-1).clamp(0,n-1)
    select=(steps+torch.arange(b,device=device,dtype=torch.int32)[:,None,None]*n)
    return nodes,positions,visible,words[:,:,:width],select,full,lengths


def terms(lm,tree,need_states=False):
    nodes,positions,visible,words,select,full,lengths=tree
    h=lm.hidden(nodes,positions,visible)
    selected=h.flatten(0,1)[select]
    values=(selected*lm.emb(words)).sum(-1)+lm.bias[words]-Z
    means=(values*full).sum(-1)/lengths.clamp(min=1)
    scores=means.masked_fill(lengths==0,-1e4)
    return (scores,selected) if need_states else scores


def group_length(lengths):
    # Use the average over real candidates. A title and a short homophone
    # may have different lengths, and permuting the alternatives must not
    # change the effective temperature of the training example.
    return lengths.float().sum(1,keepdim=True)/(lengths>0).sum(1,keepdim=True).clamp(min=1)


def plan(data,batch,seed,proof=None):
    n,w=shape(data)
    rng=np.random.default_rng(seed)
    perm=rng.permutation(len(n))
    sort=(w//2)*256+n//3
    order=perm[np.argsort(sort[perm],kind="stable")]
    chunks=[order[i:i+batch] for i in range(0,len(order),batch)]
    rng.shuffle(chunks)
    merged=np.concatenate(chunks)
    if proof is not None:
        proof.update(merged.astype("<i8",copy=False).tobytes())
        proof.update(np.asarray([len(chunk) for chunk in chunks],dtype="<i8").tobytes())
    indices=torch.as_tensor(merged,device="cuda")
    s=0
    for chunk in chunks:
        yield indices[s:s+len(chunk)],int(n[chunk].max()),int(w[chunk].max())
        s+=len(chunk)


def load_shard(i,root=Path("rank")):
    manifest=json.loads((root/f"p{i:02}.json").read_text())
    path=root/f"p{i:02}.npy"
    if digest(path)!=manifest["sha"] or digest("vocab.json")!=manifest["vocab"]:
        raise ValueError("Invalid shard")
    data=np.load(path,allow_pickle=False)
    if data.shape!=(manifest["rows"],SIZE): raise ValueError("Bad shape")
    return data,manifest["sha"]


def check(model,ids,device):
    rng=np.random.default_rng(642)
    chars="试试共享前缀完全隔离不同候选词以及零上下文情况"
    model.eval()
    for max_context,max_length in [(0,1),(3,5),(20,9),(25,12)]:
        records=[]
        items=[]
        offsets=[]
        for i in range(21):
            ctx="".join(rng.choice(list(chars),size=rng.integers(max_context+1)))
            num=rng.integers(2,9)
            choices=[chr(0x4e00+j)+"".join(rng.choice(list(chars),size=rng.integers(max_length))) for j in range(num)]
            records.append(record(ctx,choices,0,ids))
            for j,w in enumerate(choices):
                items.append(fields(ctx,w,ids))
                offsets.append(i*SLOTS+j)
        data=np.array(records,np.int16)
        n,w=(int(x.max()) for x in shape(data))
        tree=make_tree(torch.as_tensor(data,device=device),n,w)
        seq,mask=dense(items,max(len(a)+len(b)-1 for a,b in items),device)
        pred=terms(model,tree).view(-1)[offsets]
        target=model.sparse_scores(seq,mask)
        torch.testing.assert_close(pred,target,rtol=2e-4,atol=2e-4)
        if device=="cpu":
            grad=torch.autograd.grad(pred.sum(),model.layers[0].qkv.weight)[0]
            other=torch.autograd.grad(target.sum(),model.layers[0].qkv.weight)[0]
            torch.testing.assert_close(grad,other,rtol=5e-4,atol=2e-4)
    print("tree equivalence passed",device,flush=True)
