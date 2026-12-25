"""Check known private names separately from the independent natural-text benchmark."""
import json
import subprocess
import numpy as np
import onnxruntime as ort
from local_names import entries
from scale_data import OUT, OLD, pools


def run():
    opts=ort.SessionOptions()
    opts.intra_op_num_threads=2
    opts.add_session_config_entry("session.intra_op.allow_spinning","0")
    ort.disable_telemetry_events()
    root=OUT/"results"
    vocab=json.loads((root/"vocab.json").read_text())
    net=ort.InferenceSession(str(root/"ranker-int8.onnx"),opts,providers=["CPUExecutionProvider"])
    items=entries()
    prompts=["","请帮我找一下","刚才来访的是","请把邮件发给","这份材料来自","下一位发言的是"]
    known={s.split("\t")[1] for s in (OUT/"private.tsv").read_text().splitlines()}
    assert not known.intersection(prompts)
    raw=pools([k for _,k in items])
    extra={}
    for line in (OUT/"vocabulary.tsv").read_text().splitlines():
        word,spelling,*_=line.split("\t")
        extra[word]="".join(s[0] for s in spelling.split())
    keys=[k for w,k in items]+[extra[w] for w,k in items]
    res=subprocess.run([OUT/"localpool",OLD/"words.bin",OUT/"vocabulary.tsv"],
                       input="".join(k+"\n" for k in keys),text=True,capture_output=True,check=True)
    after={s.split("\t")[0]:s.split("\t")[1:] for s in res.stdout.splitlines()}
    diagnostics=[]
    for i,(word,k) in enumerate(items):
        assert all(c in vocab for c in word)
        # Put the target last to avoid credit for ties and don't supply a lookup-order prior.
        choices=[s for s in raw[k] if s!=word][:7]+[word]
        ranks=[]
        for ctx in prompts:
            ids=[[vocab.get(c,1) for c in ctx]+[2]+[vocab.get(c,1) for c in w] for w in choices]
            width=max(map(len,ids))
            x=np.array([s+[0]*(width-len(s)) for s in ids],dtype=np.int64)
            scores=net.run(None,{"ids":x})[0]
            if not np.isfinite(scores).all(): raise ValueError("Invalid scores")
            ranks.append(1+int((scores[:-1]>=scores[-1]).sum()))
        diagnostics.append(dict(index=i+1,original=raw[k].index(word)+1 if word in raw[k] else None,
                                extension_full=after[k].index(word)+1,
                                extension_short=after[extra[word]].index(word)+1,
                                int8_ranks=ranks,first=ranks.count(1)))
    print(diagnostics)
    (root/"names.json").write_text(json.dumps(diagnostics,indent=2)+"\n")


if __name__=="__main__": run()
