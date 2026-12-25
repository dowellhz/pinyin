"""Score exactly the provided pools with the bundled 8M graph, without IME heuristics."""
import argparse
import hashlib
import json
from pathlib import Path
import time

import numpy as np
import onnxruntime as ort


class Reference:
    def __init__(self, folder):
        ort.disable_telemetry_events()
        tokens=json.loads((folder/"vocab.json").read_text())["tokens"]
        self.ids={c:i for i,c in enumerate(tokens) if len(c)==1}
        cfg=ort.SessionOptions()
        cfg.intra_op_num_threads=1
        cfg.enable_cpu_mem_arena=False
        cfg.add_session_config_entry("session.intra_op.allow_spinning","0")
        self.net=ort.InferenceSession(str(folder/"lm_step.ort"),cfg,providers=["CPUExecutionProvider"])
        self.cache={name:np.empty(shape,dtype=np.float32) for name,shape in [
            ("cache_k",(6,4,0,64)),("cache_v",(6,4,0,64)),("cache_z",(0,)),("cache_h",(0,256))]}

    def scores(self,ctx,words):
        # Same shared-prefix encoding as Network::predict in SmartRanker.mm.
        nodes=[2]+[self.ids.get(c,1) for c in ctx[-64:]]
        parents=list(range(-1,len(nodes)-1))
        positions=list(range(len(nodes)))
        start=len(nodes)
        trie={}
        choices=np.zeros((len(words),max(map(len,words))),dtype=np.int64)
        steps=np.zeros_like(choices)
        for i,word in enumerate(words):
            parent=start-1
            for j,c in enumerate(word):
                token=self.ids.get(c,1)
                choices[i,j]=token
                steps[i,j]=parent
                if j+1==len(word):
                    break
                branch=parent,token
                if branch not in trie:
                    trie[branch]=len(nodes)
                    nodes.append(token)
                    parents.append(parent)
                    positions.append(start+j)
                parent=trie[branch]
        mask=np.zeros((len(nodes),len(nodes)),dtype=bool)
        for i,parent in enumerate(parents):
            if parent>=0:
                mask[i]=mask[parent]
            mask[i,i]=True
        result,=self.net.run(["scores"],dict(self.cache,visible=mask,nodes=np.array(nodes,np.int64),
            positions=np.array(positions,np.int64),steps=steps,candidates=choices,
            lengths=np.array(list(map(len,words)),np.int64)))
        if not np.isfinite(result).all():
            raise ValueError("Nonfinite score")
        return result


def main():
    p=argparse.ArgumentParser()
    p.add_argument("data",type=Path)
    p.add_argument("output",type=Path)
    p.add_argument("--graph",type=Path,default=Path("build/smart/ms"))
    args=p.parse_args()
    model=Reference(args.graph)
    start=time.monotonic()
    scores=[]
    for line in args.data.read_text().splitlines():
        t=json.loads(line)
        words=t["choices"]
        row=np.full(8,-np.inf,np.float32)
        if len(words)>1:
            row[:len(words)]=model.scores(t["context"],words)
        elif words:
            row[0]=0
        scores.append(row)
        if len(scores)%10000==0:
            print(len(scores),round(time.monotonic()-start,1),flush=True)
    np.savez(args.output,scores=np.stack(scores),sha=hashlib.sha256(args.data.read_bytes()).hexdigest(),
             graph=hashlib.sha256((args.graph/"lm_step.ort").read_bytes()).hexdigest())
    print("done",len(scores),round(time.monotonic()-start,1))


if __name__=="__main__":
    main()
