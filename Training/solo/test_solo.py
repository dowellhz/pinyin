"""Local CPU tests for the independent ranking path. No downloads or training required."""
from __future__ import annotations

import json
import copy
import io
import random
from pathlib import Path
import tempfile
import unittest
import numpy as np
import torch

from .branch import check
from .export import verify,pack
from .measure import metrics,paired,process_metrics
from .model import LM,SIZES
from .training import Valid
from .audit import check_trajectories, check_rank_runs
from .verdict import exact_sign, ratio_intervals
from .calibrate import prepare, snapshot, loss_for, BlockScales
from .branch import make_tree, shape, group_length
from .pack_rank import record
from .int4 import quantize4, pack4
from .native import packed, scale_map
from .keystrokes import sample, read_numeric, write_numeric, summarize
from .average import interpolate
from .choose import preferred
from .lineage import check_inputs
from .report import pair
from .sentence_train import restrict
from ambiguity.labels import reconcile


class SoloTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        torch.set_num_threads(2)
        torch.manual_seed(606)
        cls.ids={chr(0x4e00+i):i+4 for i in range(12284)}

    def test_shapes_and_mask(self):
        for key,count in [("8m",7905280),("16m",15981312)]:
            lm=LM(key).eval()
            self.assertEqual(sum(p.numel() for p in lm.parameters()),count)
            verify(lm,self.ids)
        mask=pack("明天",["天气","天然","天气好","今天"],self.ids)
        self.assertEqual(mask["nodes"].size,6)
        self.assertFalse(mask["visible"][-1,-2])
        self.assertTrue(mask["visible"][-1,1])
        self.assertEqual(mask["steps"][0,1],mask["steps"][1,1])
        self.assertRaises(ValueError,pack,"",[""],self.ids)
        self.assertRaises(ValueError,pack,"",["甲"*25],self.ids)

    def test_gradients(self):
        check(LM().eval(),self.ids,"cpu")

    def test_pair_direction(self):
        item=dict(pp=0.2,wins=11,losses=9,cluster_ci95=[-0.05,0.45])
        pairs={"a_vs_b":item}
        self.assertEqual(pair(pairs,"a","b"),item)
        self.assertEqual(pair(pairs,"b","a"),
                         dict(pp=-0.2,wins=9,losses=11,cluster_ci95=[-0.45,0.05]))

    def test_metrics_on_stderr(self):
        payload='{"rows":42,"warm":20}\n'
        info=process_metrics("warning\n"+payload+"2026-12-25 shutdown\n")
        self.assertEqual(info,dict(rows=42,warm=20,diagnostic_lines=2))
        self.assertRaises(ValueError,process_metrics,"warning")
        self.assertRaises(ValueError,process_metrics,payload+payload)

    def test_selected_training_shards(self):
        data={"11":{"rows":13,"sha":"a"},"1":{"rows":18,"sha":"b"}}
        args=dict(seed=1234,steps=5,batch=8,shards=[11,1])
        trial=dict(args=args,step=2,total=13,inputs={"11":"a"})
        self.assertEqual(check_inputs(trial,data),trial["inputs"])
        self.assertRaises(ValueError,check_inputs,dict(trial,total=12),data)
        self.assertRaises(ValueError,check_inputs,dict(trial,inputs={"11":"c"}),data)
        full=dict(trial,step=5,total=31,inputs={"11":"a","1":"b"})
        self.assertEqual(check_inputs(full,data),full["inputs"])
        self.assertRaises(ValueError,check_inputs,dict(full,step=4),data)
        self.assertRaises(ValueError,check_inputs,dict(full,args=dict(args,shards=[11,11])),data)

    def test_empty_and_missing(self):
        base=dict(id="chat/1/0",context="写",keys="daima",target="代码")
        records=[dict(base,choices=words) for words in ([],["待马"],["代码"],["待马","地码"],["待马","代码"])]
        with tempfile.TemporaryDirectory() as tmp:
            p=Path(tmp)/"rows"
            p.write_text("".join(json.dumps(r)+"\n" for r in records))
            valid=Valid(p,self.ids,"cpu")
            self.assertEqual(valid.labels.tolist(),[-1,-1,0,-1,1])
        scores=np.zeros((5,1,8))
        scores[4,0,1]=1
        times=np.zeros((5,1))
        times[4,0]=7
        report=metrics(records,["ms"],scores,times)["all"]
        self.assertEqual(report["rows"],5)
        self.assertEqual(report["recalled"],2)
        self.assertEqual(report["models"]["ms"]["top1"],2)
        self.assertEqual(report["models"]["ms"]["timely"],1)
        self.assertEqual(report["models"]["ms"]["promoted_second"],1)

    def test_paired(self):
        a=np.array([1,0,1,0,1],bool)
        b=np.array([0,0,0,1,1],bool)
        r=paired(a,b,np.array(list("abcde")))
        self.assertEqual((r["pp"],r["wins"],r["losses"]),(20.,2,1))
        np.testing.assert_allclose(r["ci95"],r["cluster_ci95"])
        self.assertEqual(reconcile(1.,-.5),0.)
        self.assertEqual(reconcile(1.,.5),.5)
        self.assertIsNone(reconcile(0.,None))

    def test_paired_protocol(self):
        self.assertEqual(exact_sign(3,3),1.)
        self.assertAlmostEqual(exact_sign(1,9),22/1024)
        ratios=ratio_intervals(np.repeat([[2.,1.]],200,axis=0),0,count=10)
        self.assertEqual(ratios,[[1.,1.],[.5,.5]])
        row=dict(step=12,tokens={"chat":500,"web":503},chars={"chat":450,"web":463},
                 total=1003,lr=.0001)
        self.assertEqual(check_trajectories([[row],[row]],1,1000),row)
        with self.assertRaises(ValueError):
            check_trajectories([[row],[dict(row,step=11)]],1,1000)
        samples=[dict(id=f"{k}/{i}/x",context="现在",target="出发",keys="chufa")
                 for k in ("chat","web") for i in range(10)]
        a=sample(samples,4)
        self.assertEqual(a,sample(list(reversed(samples)),4))
        self.assertEqual(len({r["id"] for r in a}),16)
        self.assertEqual(sum(r["kind"]=="word" for r in a),8)

    def test_int4_grid(self):
        vals=np.tile(np.arange(-8,8,dtype=np.int8),4).reshape(1,64)
        codes=pack4(vals)
        self.assertEqual(codes[0,:3].tolist(),[16,50,84])
        self.assertEqual(codes[0,-1],254)
        scale,q=quantize4(torch.tensor(vals).float()/16)
        np.testing.assert_array_equal(q,vals)
        self.assertEqual(float(scale[0]),1/16)
        with self.assertRaises(ValueError):
            quantize4(torch.tensor(vals).float(),torch.zeros(1))

    def test_numeric_keyboard_audit(self):
        samples=[dict(keys="ni",kind="word"),dict(keys="nihao",kind="full")]
        values=[(2,np.asarray([1.,7.1]),2,0,1),(1,np.ones(5),3,1,0)]
        with tempfile.TemporaryDirectory() as tmp:
            p=Path(tmp)/"typing.npz"
            write_numeric(p,{"ms":values})
            result=read_numeric(p,samples,["ms"])["ms"]
            self.assertEqual(summarize(samples,result,result),summarize(samples,values,values))
            bad=[(2,np.ones(2),1,1,1),values[-1]]
            write_numeric(p,{"ms":bad})
            with self.assertRaises(ValueError): read_numeric(p,samples,["ms"])

    def test_rank_mining_and_averaging(self):
        lengths=torch.tensor([[1,5,0,0],[1,1,2,0]])
        torch.testing.assert_close(group_length(lengths),torch.tensor([[3.],[4./3]]))
        torch.testing.assert_close(group_length(lengths),group_length(lengths.flip(1)))
        words=[chr(0x4e00+i)+"样" for i in range(16)]
        picked=restrict(words,words[-1],random.Random(9))
        self.assertEqual(picked[:4],words[:4])
        self.assertEqual(len(set(picked)),8)
        self.assertIn(words[-1],picked)
        for invalid in (words[:1],words+[words[-1]],words+["超长项"]):
            self.assertFalse(restrict(invalid,words[0],random.Random(1)))
        states=[dict(v=torch.tensor([1.,3.])),dict(v=torch.tensor([3.,1.]))]
        mixed=interpolate(states,[.25,.75])
        torch.testing.assert_close(mixed["v"],torch.tensor([2.5,1.5]))
        with self.assertRaises(ValueError): interpolate(states,[-.1,1.1])

    def test_matched_ranking_data(self):
        data={"1":dict(sha="a",rows=9,vocab="v"),"2":dict(sha="b",rows=15,vocab="v")}
        run=dict(steps=4,total=24,order="same",vocab="v",inputs={"1":"a","2":"b"},
                 args=dict(batch=8,shards=[2,1],size="8m"))
        other=dict(run,args=dict(run["args"],size="16m"))
        self.assertEqual(check_rank_runs([run,other],data)["total"],24)
        for change in (dict(order="different"),dict(total=23),dict(inputs={"1":"b","2":"a"})):
            with self.assertRaises(ValueError): check_rank_runs([run,dict(other,**change)],data)
        partial=dict(run,steps=3)
        with self.assertRaises(ValueError): check_rank_runs([partial,partial],data)

    def test_selection(self):
        ok=dict(mean_pp=75.,mib=20.,passed=True,fast=True)
        scores={"wide":ok,"small":dict(ok,mean_pp=74.95,mib=13.),
                "regression":dict(ok,mean_pp=76.,passed=False),
                "slow":dict(ok,mean_pp=77.,fast=False)}
        self.assertEqual(preferred(scores),"small")
        scores["small"]["mean_pp"]=74.94
        self.assertEqual(preferred(scores),"wide")
        with self.assertRaises(ValueError): preferred({"slow":scores["slow"]})

    def test_calibrated_checkpoint(self):
        ref=LM().requires_grad_(False)
        model=copy.deepcopy(ref).requires_grad_(True)
        grids=prepare(model)
        records=[record("我",["学习","学习了","学"],0,self.ids),
                 record("",["学习","学会","回来","学"],1,self.ids)]
        table=np.asarray(records,dtype=np.int16)
        n,w=shape(table)
        data=torch.from_numpy(table)
        tree=make_tree(data,int(n.max()),int(w.max()))
        loss=loss_for(model,ref,tree,data[:,0].long(),.08)
        loss.backward()
        self.assertGreater(float(grids["emb"].change.grad.abs().max()),0.)
        self.assertIsNone(model.emb.parametrizations.weight.original.grad)
        with torch.no_grad():
            grids["emb"].change.add_(.01)
        ck=snapshot(model,ref,grids)
        plain=LM()
        plain.load_state_dict(ck["model"])
        torch.testing.assert_close(plain(data[:,12:16].long()),model(data[:,12:16].long()))
        with tempfile.TemporaryDirectory() as tmp:
            path=Path(tmp)/"ck.pt"
            torch.save(ck,path)
            weights=io.BytesIO()
            with self.assertRaises(ValueError): scale_map(plain,path,8)
            packed(plain,weights,4,scale_map(plain,path,4))
            self.assertEqual(len(weights.getvalue()),4341792)
            ck["block_scales"].pop("emb")
            torch.save(ck,path)
            with self.assertRaises(ValueError): scale_map(plain,path,4)

    def test_trainable_codes(self):
        w=torch.randn(4,64,requires_grad=True)
        grid=BlockScales(w,update_codes=True)
        with torch.no_grad():
            w[0,0]=0.
        grid(w).square().sum().backward()
        self.assertGreater(float(w.grad.abs().sum()),0.)
        self.assertGreater(float(grid.change.grad.abs().sum()),0.)
        with torch.no_grad():
            w[0,0]+=grid.initial[0]*2
            grid.change.add_(.03)
        _,q=quantize4(grid(w),grid.scales())
        self.assertEqual(q[0,0],2)

if __name__=="__main__": unittest.main()
