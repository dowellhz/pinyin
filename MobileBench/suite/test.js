"use strict";
const fs=require("node:fs"),vm=require("node:vm"),path=require("node:path");
const assert=require("node:assert/strict");
const {bank,engine,phone,weights}=require("./score"),{publish}=require("./cli");
const B=require("../metrics"),v1=require("../bench");
const dev=bank("dev"),hold=bank("holdout");
const tasks=[...dev.rank,...hold.rank];
for(const k of ["target","id"])assert.equal(new Set(tasks.map(t=>t[k])).size,1000);
const seen=new Set([...dev.rank,...v1.bank.rank].flatMap(t=>[t.keys,t.clean,t.target]));
assert.ok(hold.rank.every(t=>![t.keys,t.clean,t.target].some(k=>seen.has(k))));
for(const [i,n] of [150,150,120,120,100,80,100,80,50,50].entries()){
  const group=t=>t.id.startsWith("ABCDEFGHIJ"[i]);
  assert.equal(dev.rank.filter(group).length,n*.8);
  assert.equal(hold.rank.filter(group).length,n*.2);
}
for(const data of [dev,hold]){
  for(const t of data.rank){
    if(t.id.startsWith("E")){
      const pair=data.rank.filter(x=>x.keys===t.keys&&x.id[0]==="E");
      assert.equal(pair.length,2);assert.ok(t.context);
      assert.notEqual(pair[0].context,pair[1].context);
    }
    if("CD".includes(t.id[0]))assert.notEqual(t.keys,t.clean);
    else assert.equal(t.keys,t.clean);
  }
}
for(const [target,key] of [["了解","liaojie"],["代码重构","daimachonggou"],["中国银行","zhongguoyinhang"],
 ["音乐","yinyue"],["便宜","pianyi"],["晚上睡觉之前记得把窗户关上","wanshangshuijiaozhiqianjidebachuanghuguanshang"]])
  assert.equal(tasks.find(t=>t.target===target).clean,key);
assert.equal(Object.values(weights).reduce((a,b)=>a+b),100);
const raw=dev.rank.map(t=>({id:t.id,candidates:[{text:t.target,consumed:t.keys.length}],trials:0}));
const perfect=engine(dev,raw,"测试",5);
assert.equal(perfect.coverage,50);
assert.equal(perfect.total,null);
assert.equal(perfect.both,40);
assert.equal(perfect.points.个性化,null);
const x=raw.find(r=>r.id==="E001");
x.candidates[0].consumed--;
const partial=engine(dev,raw,"测试",5);
assert.equal(partial.both,39);
assert.equal(partial.stats.one,799/800);
assert.throws(()=>engine(dev,raw.slice(1),"测试",5));
assert.throws(()=>engine(dev,[...raw.slice(1),raw[1]],"测试",5));
const opts={version:dev.version,source:"phone",name:"合成测试",seed:"42",participant:"P01",
  device:"模拟设备",network:"离线",layout:"全键",learning:"新配置",hand:"双手"};
const order=B.order(dev,"rank",800,42);
const rounds=Array.from({length:20},(_,i)=>({...opts,mode:"rank",rows:order.slice(i*40,i*40+40)
  .map(t=>t.id[0]==="J"?{id:t.id,rank:2,trials:1,visible:true}:{id:t.id,rank:1,visible:true})}));
const copy={...opts,mode:"copy",rows:B.order(dev,"copy",20,42).map(t=>({
  ...B.transcription(t,t.target,1000,0),extra:0,once:true}))};
const reports=[...rounds,copy];
const observed=Object.entries(require("../device").labels).map(([k])=>{
  const n=k==="wake_ms"?10:["candidate_ms","commit_ms"].includes(k)?50:1;
  return k+"\t"+Array(n).fill(k.endsWith("_5")?5:1).join(" ");
}).join("\n");
const full=phone(dev,reports,observed);
assert.equal(full.total,100);assert.equal(full.copy.once,1);assert.equal(full.copy.extra100,0);
assert.equal(phone(dev,rounds).coverage,60);
assert.equal(phone(dev,reports,observed.replace("no_lost_text\t1","no_lost_text\t0")).veto.length,1);
assert.equal(phone(dev,reports,observed.replace("no_crash\t1","no_crash\t-")).total,null);
assert.equal(phone(dev,reports,observed.replace(/wake_ms[^\n]*/,"wake_ms\t1")).points.性能资源,null);
assert.throws(()=>phone(dev,reports.slice(1)));
assert.throws(()=>phone(dev,[...reports,rounds[0]]));
assert.throws(()=>phone(dev,[...rounds,{...copy,device:"其他"}]));
assert.throws(()=>phone(dev,[...rounds,{...copy,version:"zh-mobile-1"}]));
const clone=structuredClone(reports);
clone.flatMap(r=>r.rows).find(x=>x.id[0]==="J").trials=0;
assert.throws(()=>phone(dev,clone));
fs.mkdirSync(path.resolve(__dirname,"../../build"),{recursive:true});
const tmp=fs.mkdtempSync(path.resolve(__dirname,"../../build/bench-test-"));
function renderReport(results){
  publish(dev,results,tmp);
  const html=fs.readFileSync(path.join(tmp,"对比报告.html"),"utf8");
  const ids={},document={getElementById(id){return ids[id]??={value:({group:"全部场景",kind:"全部题目"})[id]||""}}};
  vm.runInNewContext(html.split("<script>")[1].split("</script>")[0],{document});
  assert.match(ids.count.textContent,/800 题/);
  ids.search.value="bianyi";ids.search.oninput();assert.match(ids.cases.innerHTML,/变异/);
  return ids;
}
try{
  const ids=renderReport([perfect,partial]);
  ids.kind.value="失去首选";ids.kind.oninput();assert.match(ids.count.textContent,/^1 题/);
  assert.match(renderReport([full]).metrics.innerHTML,/一次上屏率/);
  assert.throws(()=>publish(dev,[full,partial],tmp));
  // Run one 40-item round using the generated page, including repeated learning.
  const file=path.join(tmp,"page.html");v1.build([],dev,file);
  const page=fs.readFileSync(file,"utf8");assert.ok(!page.includes('"id":"'+hold.rank[0].id+'"'));
  let elements,stored;
  const root={set innerHTML(html){
    elements={};
    for(const [,id] of html.matchAll(/ id="([^"]+)"/g))elements[id]={value:"",checked:false,focus(){}};
  }};
  const context={document:{getElementById:id=>id==="app"?root:elements[id]},window:{scrollTo(){}},
    performance:{now:()=>1},localStorage:{getItem(){return null;},setItem(k,v){stored=JSON.parse(v);}}};
  vm.runInNewContext(page.split("<script>")[1].split("</script>")[0],context);
  elements.rank.onclick();
  for(const k of ["participant","device","name","learning","network","layout","hand","seed"])elements[k].value=opts[k];
  elements.size.value="第 2 轮 · 40 题";elements.start.onclick();
  for(let i=0;i<40;i++){
    elements.go.onclick();elements.box.value="a";elements.n2.onclick();
    if(elements.l2)elements.l2.onclick();
  }
  assert.deepEqual(stored[0].rows.map(x=>x.id),order.slice(40,80).map(t=>t.id));
  assert.ok(stored[0].rows.some(x=>x.trials===2));
}finally{fs.rmSync(tmp,{recursive:true,force:true});}
console.log("PASS · 千题分层、保留集隔离、分轮录入、学习、配对、红线、评分和报告交互");
