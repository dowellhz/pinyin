"use strict";
const v1=require("../bench");
const B=require("../metrics");
const audit=require("../device");
const weights={候选准确:25,输入效率:20,拼音纠错:15,上下文:10,个性化:10,性能资源:10,操作体验:5,隐私离线:5};
const sum=xs=>xs.reduce((a,b)=>a+b,0);
const clamp=x=>Math.min(1,Math.max(0,x));
const config=["device","network","learning","layout","hand","participant","seed"];

function bank(split){
  if(!["dev","holdout"].includes(split)) throw Error("请指定 dev 或 holdout");
  const rank=v1.load("suite/"+split+".tsv");
  const expected=split==="dev"?800:200;
  if(rank.length!==expected || rank.some(t=>!t.target||!/^([A-J])\d{3}$/.test(t.id)||
     !/^[a-z]{1,63}$/.test(t.keys)||!/^[a-z]{1,63}$/.test(t.clean))) throw Error("题库格式错误");
  return {rank,copy:v1.bank.copy,version:split==="dev"?"zh-mobile-2.1-dev":"zh-mobile-2-holdout",split};
}

function engine(data,records,name,interval){
  if(!Number.isFinite(interval)||interval<0) throw Error("请确认回放间隔");
  const r=v1.score(records,name,interval,data.rank);
  const raw=new Map(records.map(x=>[x.id,x]));
  if(r.latency && records.some(x=>!x.times)) throw Error("部分题目缺少计时");
  for(const row of r.rows) if(row.id.startsWith("J")) row.trials=raw.get(row.id).trials;
  return evaluate(data,{...r,version:data.version});
}

function phone(data,reports,tsv){
  const rank=reports.filter(r=>r.mode==="rank");
  const copy=reports.filter(r=>r.mode==="copy");
  const first=rank[0];
  if(!first||copy.length>1) throw Error("需要候选报告，抄写报告至多一份");
  for(const r of reports){
    if(r.source!=="phone"||!r.name?.trim()||r.name!==first.name||
       config.some(k=>typeof r[k]!=="string"||!r[k].trim()||r[k]!==first[k])||
       !/^\d{1,9}$/.test(r.seed)) throw Error("报告的输入法、设备、测试条件或种子不一致");
    B.validate(r,data);
  }
  const rows=rank.flatMap(r=>r.rows);
  const order=B.order(data,"rank",data.rank.length,Number(first.seed));
  const pos=new Map(order.map((t,i)=>[t.id,i]));
  for(const row of rows) if(typeof row.visible!=="boolean"||(row.rank===1&&!row.visible)||(!row.rank&&row.visible))
    throw Error("首屏可见性异常 "+row.id);
  for(const r of rank) if(r.rows.some((row,i)=>pos.get(row.id)!==pos.get(r.rows[0].id)+i))
    throw Error("候选报告题序异常");
  const prompts=B.order(data,"copy",data.copy.length,Number(first.seed));
  if(copy.length && copy[0].rows.some((row,i)=>row.id!==prompts[i].id))
    throw Error("抄写报告题序异常");
  return evaluate(data,{...first,rows},copy[0],tsv);
}

function evaluate(data,r,copy,tsv=""){
  const stats=B.validate(r,data);
  if(!stats.complete) throw Error("正式评分须完成所有候选题，不能跳过");
  const index=new Map(r.rows.map(x=>[x.id,x]));
  const rows=data.rank.map(t=>index.get(t.id));
  const pairs=new Map(),trials=Array(7).fill(0);
  for(const t of data.rank){
    const row=index.get(t.id);
    if(t.id.startsWith("E")){
      if(!pairs.has(t.keys)) pairs.set(t.keys,[]);
      pairs.get(t.keys).push(row.rank);
    }
    if(t.id.startsWith("J")){
      const n=row.trials;
      if(!Number.isInteger(n)||n<0||n>6||(row.rank===1)!==(n===0)) throw Error("学习次数异常 "+t.id);
      trials[n]++;
    }
  }
  const observed=sum(trials)-trials[0];
  const learning=observed?sum(trials.slice(1).map((n,i)=>n*(5-i)))/(5*observed):null;
  const paired=[...pairs.values()];
  if(!paired.length||paired.some(p=>p.length!==2)) throw Error("上下文题没有成对");
  const both=paired.filter(p=>p.every(n=>n===1)).length;
  const group=k=>stats.groups[data.rank.find(t=>t.id.startsWith(k)).group].score/100;
  const points=Object.fromEntries(Object.keys(weights).map(k=>[k,null]));
  points.候选准确=25*sum([..."ABCFGHI"].map(group))/7;
  points.拼音纠错=15*group("D");
  points.上下文=5*group("E")+5*both/paired.length;
  if(observed)points.个性化=10*learning;
  const result={version:data.version,source:r.source,name:r.name,rows,stats,points,trials,both,pairs:paired.length,
    settings:Object.fromEntries(config.map(k=>[k,r[k]])),latency:r.latency,veto:[],missingChecks:[]};
  if(r.source==="phone"){
    if(copy){
      const c=B.validate(copy,data);
      if(!c.complete) throw Error("抄写须完成全部 20 题");
      const charCount=sum(data.copy.map(t=>B.count(t.target)));
      for(const row of copy.rows){
        if(row.extra!=null&&(!Number.isSafeInteger(row.extra)||row.extra<0)) throw Error("额外操作次数异常");
        if(row.once!=null&&(typeof row.once!=="boolean"||(row.once&&row.edits))) throw Error("一次上屏记录异常");
      }
      result.copy=c;
      if(copy.rows.every(x=>x.once!=null&&x.extra!=null)){
        c.once=copy.rows.filter(x=>x.once).length/c.n;
        c.extra100=100*sum(copy.rows.map(x=>x.extra))/charCount;
        points.输入效率=8*clamp(c.net/100)+4*clamp(1-c.cer/.05)+4*c.once+4*clamp(1-c.extra100/25);
      }
    }
    const a=audit(tsv);
    result.device=a.metrics;
    const value=k=>a.metrics[audit.labels[k]];
    const ok=k=>Number(value(k).passed===value(k).total);
    const safety=["no_lost_text","no_crash","no_stuck","secret_safe"];
    result.veto=safety.filter(k=>value(k)&&!ok(k)).map(k=>audit.labels[k]);
    result.missingChecks=safety.filter(k=>!value(k)).map(k=>audit.labels[k]);
    const limits={wake_ms:[200,1200,10],candidate_ms:[50,250,50],commit_ms:[50,250,50],
      memory_mib:[50,250,1],battery_pct_30m:[2,12,1]};
    if(Object.entries(limits).every(([k,[,,min]])=>value(k)?.n>=min))
      points.性能资源=sum(Object.entries(limits).map(([k,[lo,hi]])=>2*clamp((hi-value(k).p95)/(hi-lo))));
    if(["comfort_5","control_5","readable","accessible"].every(value))
      points.操作体验=1.5*(value("comfort_5").p50+value("control_5").p50-2)/4+ok("readable")+ok("accessible");
    if(["offline_ok","erase_ok","secret_safe"].every(value))
      points.隐私离线=2*ok("offline_ok")+ok("erase_ok")+2*ok("secret_safe");
  }
  result.coverage=sum(Object.keys(weights).filter(k=>points[k]!=null).map(k=>weights[k]));
  result.subtotal=sum(Object.values(points).filter(x=>x!=null));
  result.total=result.coverage===100&&!result.missingChecks.length?result.subtotal:null;
  return result;
}
module.exports={bank,engine,phone,weights};
