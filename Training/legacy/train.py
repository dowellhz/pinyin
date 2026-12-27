"""Validate a prepared QingPin set by default. Training needs an explicit --train."""
import argparse
from array import array
import mmap
import hashlib
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import sys

if __name__ == "__main__" and "--train" not in sys.argv:
    os.environ["CUDA_VISIBLE_DEVICES"] = ""

import torch
from ranker import Ranker, VOCAB, batch, logits, selfcheck


class TrainingRows:
    """Keep only offsets in RAM. Shuffle these instead of a million Python dicts."""
    def __init__(self, path, offsets):
        self.offsets = offsets
        with path.open("rb") as f:
            self.src = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)

    def __len__(self):
        return len(self.offsets)

    def __getitem__(self, part):
        if not isinstance(part, slice):
            raise TypeError("Use batch slices")
        result = []
        for offset in self.offsets[part]:
            self.src.seek(offset)
            result.append(json.loads(self.src.readline()))
        return result


def read_data(root):
    manifest = json.loads((root/"manifest.json").read_text())
    for name in ("train.jsonl","valid.jsonl","test.jsonl","tokens.json","credits.tsv"):
        with (root/name).open("rb") as src:
            digest = hashlib.file_digest(src, "sha256").hexdigest()
        if digest!=manifest["files"][name]:
            raise ValueError(f"Checksum mismatch for {name}")
    tokens = json.loads((root/"tokens.json").read_text())
    if tokens[:3]!=["<pad>","<unk>","<sep>"] or len(set(tokens))!=len(tokens) or len(tokens)>VOCAB:
        raise ValueError("Invalid vocabulary")
    ids, folds, sentences, data = set(), {}, set(), {}
    for split in ("train","valid","test"):
        items = array("Q") if split=="train" else []
        path = root/(split+".jsonl")
        with path.open("rb") as src:
            offset = 0
            for line in src:
                t = json.loads(line)
                text = t["context"]+t["target"]
                if (t["id"] in ids or text in sentences or folds.setdefault(t["keys"],split)!=split):
                    raise ValueError("Repeated source sentence, ID or spelling across splits")
                ids.add(t["id"])
                sentences.add(text)
                if split=="train" and (len(t["choices"])<2 or t["target"] not in t["choices"]):
                    raise ValueError("Invalid ranking example")
                if split=="train":
                    items.append(offset)
                    offset += len(line)
                elif split=="valid":
                    items.append(t)
        if split!="test":
            if not items:
                raise ValueError("Empty split")
            data[split] = TrainingRows(path, items) if split=="train" else items
    return data, {c:i for i,c in enumerate(tokens)}


def batches(rows, size):
    for start in range(0,len(rows),size):
        yield rows[start:start+size]


def score(model, rows, vocab, device):
    ids, sizes, labels = batch(rows, vocab)
    with torch.autocast(device.type, dtype=torch.bfloat16, enabled=device.type=="cuda"):
        scores = model(ids.to(device))
    return logits(scores, sizes), labels.to(device)


@torch.no_grad()
def validate(model, rows, vocab, device, size):
    model.eval()
    singles = sum(r["choices"]==[r["target"]] for r in rows)
    subset = [r for r in rows if r["target"] in r["choices"] and len(r["choices"])>1]
    correct = singles
    for part in batches(subset, size):
        pred, labels = score(model, part, vocab, device)
        correct += (pred.argmax(1)==labels).sum().item()
    return dict(total=len(rows), top1=correct, recalled=singles+len(subset),
                engine_top1=sum(r["target"] in r["choices"][:1] for r in rows))


def require_idle():
    # Check via NVML's CLI before creating a CUDA context. Never evict a service.
    def query(field):
        return subprocess.check_output(["nvidia-smi","-i","0","--query-"+field,
                                        "--format=csv,noheader,nounits"], text=True).strip()
    if query("compute-apps=pid") or int(query("gpu=memory.free")) < 8192:
        raise SystemExit("GPU 0 is busy or low on memory. No training started.")


def main():
    p = argparse.ArgumentParser(allow_abbrev=False)
    p.add_argument("--data", type=Path, default=Path("data/v1"))
    p.add_argument("--train", action="store_true")
    p.add_argument("--output", type=Path, default=Path("checkpoints/run1"))
    p.add_argument("--batch-size", type=int, default=16)
    p.add_argument("--epochs", type=int, default=2)
    p.add_argument("--seed", type=int, default=42)
    args = p.parse_args()
    if min(args.batch_size,args.epochs)<1:
        p.error("Expected positive batch size and epochs")
    data, vocab = read_data(args.data)
    print("Train",len(data["train"]),"valid",len(data["valid"]),"vocab",len(vocab),flush=True)
    if not args.train:
        selfcheck()
        sample = batch(data["train"][:args.batch_size],vocab)
        print("CPU only, data checks OK, first batch", list(sample[0].shape))
        return
    require_idle()
    if shutil.disk_usage(Path.cwd()).free < 2**31:
        raise SystemExit("Insufficient disk space")
    os.environ["CUDA_VISIBLE_DEVICES"] = "0"
    device=torch.device("cuda:0")
    if not torch.cuda.is_available() or not torch.cuda.is_bf16_supported():
        raise SystemExit("Requires a BF16-capable CUDA device")
    args.output.mkdir(parents=True,exist_ok=False)
    torch.manual_seed(args.seed)
    rng = random.Random(args.seed)
    model = Ranker().to(device)
    opt = torch.optim.AdamW(model.parameters(), lr=2e-4, weight_decay=.01, fused=True)
    for epoch in range(1,args.epochs+1):
        model.train()
        rng.shuffle(data["train"].offsets)
        for i,part in enumerate(batches(data["train"], args.batch_size),1):
            opt.zero_grad(set_to_none=True)
            pred, labels = score(model,part,vocab,device)
            loss = torch.nn.functional.cross_entropy(pred, labels)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(model.parameters(), 1., error_if_nonfinite=True)
            opt.step()
            if i==1 or i%100==0:
                print("epoch",epoch,"step",i,"loss",round(loss.item(),5),flush=True)
        result = validate(model,data["valid"],vocab,device,args.batch_size)
        print(json.dumps(result),flush=True)
        temp = args.output/"pending.pt"
        torch.save(dict(epoch=epoch, model=model.state_dict(), vocab=vocab, valid=result,
                        seed=args.seed, manifest=(args.data/"manifest.json").read_text()),temp)
        temp.replace(args.output/f"epoch-{epoch}.pt")


if __name__ == "__main__":
    main()
