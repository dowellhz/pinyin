"""QingPin causal character models with shared embedding and output weights."""
import math
import torch
from torch import nn
import torch.nn.functional as F

VOCAB=12288
LAYERS=6
SIZES={"8m": (256, 1024), "16m": (384, 1664)}
POS=32
MAX_CTX=20
Z=12.0
BOS=2
EOS=3


class Block(nn.Module):
    def __init__(self, dim, ff):
        super().__init__()
        self.dim=dim
        self.heads=dim//64
        self.attn_ln=nn.LayerNorm(dim)
        self.qkv=nn.Linear(dim,3*dim)
        self.proj=nn.Linear(dim,dim)
        self.ffn=nn.Sequential(nn.LayerNorm(dim),nn.Linear(dim,ff),nn.GELU(),nn.Linear(ff,dim))

    def forward(self,x,visible=None):
        batch,length,_=x.shape
        q,k,v=self.qkv(self.attn_ln(x)).view(batch,length,3,self.heads,64).permute(2,0,3,1,4).unbind()
        if visible is None:
            z=F.scaled_dot_product_attention(q,k,v,is_causal=True)
        else:
            z=F.scaled_dot_product_attention(q,k,v,attn_mask=visible)
        x=x+self.proj(z.transpose(1,2).reshape(batch,length,self.dim))
        return x+self.ffn(x)


class LM(nn.Module):
    def __init__(self, size="8m"):
        super().__init__()
        self.size=size
        dim,ff=SIZES[size]
        self.emb=nn.Embedding(VOCAB,dim)
        self.pos=nn.Embedding(POS,dim)
        self.layers=nn.ModuleList(Block(dim,ff) for _ in range(LAYERS))
        self.out_ln=nn.LayerNorm(dim)
        self.bias=nn.Parameter(torch.zeros(VOCAB))
        for layer in self.modules():
            if isinstance(layer,(nn.Linear,nn.Embedding)):
                nn.init.normal_(layer.weight,std=.02)
                if isinstance(layer,nn.Linear): nn.init.zeros_(layer.bias)
        for b in self.layers:
            nn.init.normal_(b.proj.weight,std=.02/math.sqrt(2*LAYERS))
            nn.init.normal_(b.ffn[-1].weight,std=.02/math.sqrt(2*LAYERS))

    def hidden(self,ids,positions=None,visible=None):
        if positions is None: positions=torch.arange(ids.shape[1],device=ids.device)
        x=self.emb(ids)+self.pos(positions.clamp(max=POS-1))
        for layer in self.layers: x=layer(x,visible)
        return self.out_ln(x)

    def forward(self,ids):
        return F.linear(self.hidden(ids),self.emb.weight,self.bias)

    def sparse_scores(self,seq,mask):
        # seq has BOS followed by context and the candidate. The mask selects only candidate chars.
        h=self.hidden(seq[:,:-1])
        tok=seq[:,1:]
        v=(h*self.emb(tok)).sum(-1)+self.bias[tok]-Z
        return (v*mask).sum(-1)/mask.sum(-1).clamp(min=1)


class BranchScorer(nn.Module):
    """Tree nodes hold context and unique word prefixes. Only read requested output logits."""
    def __init__(self,lm):
        super().__init__()
        self.lm=lm

    def forward(self,nodes,positions,visible,steps,candidates,lengths):
        states=self.lm.hidden(nodes.unsqueeze(0),positions,visible)[0]
        y=(states[steps]*self.lm.emb(candidates)).sum(-1)+self.lm.bias[candidates]-Z
        valid=torch.arange(candidates.size(1),device=nodes.device)[None,:]<lengths[:,None]
        return (y*valid).sum(-1)/lengths.float()
