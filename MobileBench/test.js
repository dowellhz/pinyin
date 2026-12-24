"use strict";
const assert=require("node:assert/strict"),fs=require("node:fs"),vm=require("node:vm");
const {bank,score}=require("./bench");
const B=require("./metrics");
assert.equal(bank.rank.length,80);
assert.equal(bank.copy.length,20);
assert.ok(bank.rank.every(t=>/^[a-z]{2,63}$/.test(t.keys)&&t.target));
assert.equal(B.distance("你好，世界","你号，世界"),1);
assert.equal(B.distance("你好","好你"),2);
assert.equal(B.distance("","1😄"),2);
assert.equal(B.distance("é","e\u0301"),0);
assert.equal(B.toNine("nihao"),"64426");
assert.equal(B.toNine("abcdefghijklmnopqrstuvwxyz"),"22233344455566677778889999");
for(const [mode,limit,n] of [["copy",5,5],["rank",16,8]]){
  const order=B.order(bank,mode,limit,42);
  assert.deepEqual(order,B.order(bank,mode,limit,42));
  assert.notDeepEqual(order,B.order(bank,mode,limit,12));
  assert.equal(new Set(order.map(t=>t.group)).size,n);
  assert.equal(new Set(order.map(t=>t.id)).size,limit);
}
const base=bank.rank.map(t=>({id:t.id,candidates:[{text:t.target,consumed:t.keys.length}]}));
const perfect=score(base,"A",0);
assert.equal(B.validate(perfect,bank).score,100);
assert.throws(()=>score(base.slice(1),"A"));
base[0].candidates[0].consumed--;
const partial=score(base,"A");
assert.equal(partial.rows[0].rank,0);
assert.equal(B.validate(partial,bank).one,79/80);
assert.equal(B.validate(partial,bank).score,98.75);
assert.ok(B.comparable(perfect,partial));
assert.ok(!B.comparable(perfect,{...partial,source:"phone"}));
assert.throws(()=>B.summary("rank",[{id:"A01",rank:9}],bank));
assert.throws(()=>B.summary("rank",[partial.rows[0],partial.rows[0]],bank));
const sample=B.summary("rank",[1,2,3,8,0].map((rank,i)=>({rank,id:base[i].id})),bank);
assert.equal(sample.score,null);
assert.equal(sample.three,.6);
assert.equal(sample.eight,.8);
assert.equal(sample.mrr,(1+.5+1/3+1/8)/5);
assert.equal(B.summary("rank",[{id:"A01",skip:true}],bank).one,null);
const t=bank.copy[0],len=B.count(t.target);
const copy=B.transcription(t,t.target.slice(1),30000,2);
const stats=B.summary("copy",[{...copy,taps:2*(len-1)}],bank);
assert.equal(stats.cer,1/len);
assert.equal(stats.net,2*(len-1));
assert.equal(stats.tapsPerChar,2);
assert.equal(stats.deletes100,200/len);
assert.throws(()=>B.summary("copy",[{...copy,ms:0}],bank));

// Exercise the generated JS state transitions with a minimal event/DOM fixture.
// This is not a physical phone or an estimate of actual user performance.
const template=fs.readFileSync(__dirname+"/page.html","utf8");
const program=fs.readFileSync(__dirname+"/metrics.js","utf8")+
  "\nconst DATA="+JSON.stringify({bank,reports:[]})+";\n"+fs.readFileSync(__dirname+"/ui.js","utf8");
let html,elements,now=0,stored="",files=[];
const root={
  set innerHTML(value){
    html=value;elements={};
    for(const [,tag,id] of value.matchAll(/<(\w+)[^>]*? id="([^"]+)"/g)){
      elements[id]={value:"",focus(){},checked:false};
      if(tag==="select"){
        const opts=value.split('id="'+id+'"')[1].split("</select>")[0];
        elements[id].value=opts.match(/<option selected>([^<]*)/)?.[1]||opts.match(/<option[^>]*>([^<]*)/)[1];
      }
    }
  }
};
const ctx=vm.createContext({performance:{now:()=>now},document:{
  getElementById:id=>id==="app"?root:elements[id],createElement:()=>({click(){},remove(){}}),
  body:{append(){}},hidden:false
},window:{scrollTo(){}},localStorage:{getItem(){return stored;},setItem(k,v){stored=v;}},
  URL:{createObjectURL(b){files.push(b);return "blob:test";}},Blob,setTimeout(){}});
vm.runInContext(template.replace("/*PROGRAM*/",()=>program).split("<script>")[1].split("</script>")[0],ctx);
const click=id=>elements[id].onclick();
function begin(rank){
  click(rank?"rank":"copy");
  Object.assign(elements.name,{value:"测试输入法"});
  elements.participant.value="A";
  elements.seed.value="42";
  elements.device.value="手机";
  click("start");click("go");
}
begin(false);
elements.box.onpaste({preventDefault(){}});
click("done");assert.ok(elements.message.textContent.includes("重测"));
click("retry");click("go");
elements.box.oncompositionstart();
click("done");assert.ok(elements.message.textContent.includes("选词"));
now=1234;elements.box.value="样例禁止保存";elements.box.oncompositionend();
now=5678;click("done");click("next");click("exit");
assert.ok(!stored.includes("样例禁止保存"));
assert.equal(JSON.parse(stored)[0].rows[0].ms,1234);
click("json");click("csv");assert.equal(files.length,2);
click("again");begin(true);
elements.box.oncompositionstart();elements.visible.checked=true;
click("n2");click("go");click("skip");click("exit");
const obs=JSON.parse(stored)[1].rows;
assert.equal(obs[0].visible,true);
assert.equal(obs[0].rank,2);
assert.equal(obs[1].skip,true);
assert.ok(html.includes("部分结果"));
click("back");assert.ok(html.includes("同条件对比"));
console.log("PASS · 题库、随机分层、计分、计时、输入法组合事件、重测、跳过、隐私、导出、比较");
const audit=require("./device");
assert.equal(audit(fs.readFileSync(__dirname+"/device.tsv","utf8")).missing.length,16);
const review=audit("candidate_ms\t20 30 10\nno_crash\t1 0 1");
assert.equal(review.failed.length,1);
assert.equal(review.metrics["触键至候选可见 ms"].p50,20);
assert.throws(()=>audit("no_crash\t2"));
console.log("PASS · 设备实测缺项、异常值、失败和分位数");
