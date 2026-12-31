#!/usr/bin/env node
"use strict";
const fs=require("node:fs"), path=require("node:path"), os=require("node:os");
const B=require("./metrics");
const read=p=>fs.readFileSync(p,"utf8");
const local=p=>read(path.join(__dirname,p));
const dir=path.resolve(__dirname,"../build/mobile-bench");
const index=path.join(dir,"MobileBench.html");
function load(file){
  const [head,...lines]=local(file).trim().split(/\r?\n/);
  const cols=head.split("\t"), seen=new Set();
  return lines.map(line=>{
    const values=line.split("\t");
    if(values.length!==cols.length || !values[0] || seen.has(values[0])) throw Error(line);
    seen.add(values[0]);
    return Object.fromEntries(cols.map((c,i)=>[c,values[i]]));
  });
}
const bank={rank:load("cases.tsv"),copy:load("copy.tsv")};
function score(records,name,delay,tasks=bank.rank){
  const map=new Map(records.map(r=>[r.id,r])), times=[];
  if(records.length!==tasks.length||map.size!==records.length) throw Error("引擎输出须每题一行，题号不得重复");
  const rows=tasks.map(t=>{
    const r=map.get(t.id);
    if(!r || !Array.isArray(r.candidates) || !r.candidates.every(c=>typeof c.text==="string"&&
       Number.isInteger(c.consumed)&&c.consumed>0&&c.consumed<=t.keys.length)) throw Error("候选格式异常 "+t.id);
    if(r.times!=null){
      if(!Array.isArray(r.times)||r.times.length!==t.keys.length||
         !r.times.every(t=>Number.isFinite(t)&&t>=0)) throw Error("计时格式异常 "+t.id);
      times.push(...r.times);
    }
    const candidates=r.candidates.slice(0,8);
    const rank=candidates.findIndex(c=>c.text.normalize("NFC")===t.target&&c.consumed===t.keys.length)+1;
    return {id:r.id,rank,first:candidates[0]?.text||"",consumed:candidates[0]?.consumed||0};
  });
  const report={name,version:B.version,source:"engine",mode:"rank",layout:"全键",rows};
  if(times.length) report.latency={keys:times.length,p50:B.quantile(times,.5),p95:B.quantile(times,.95),p99:B.quantile(times,.99),interval:delay};
  return report;
}
function describe(r){
  const s=B.validate(r,bank), fmt=n=>n==null?"—":n.toFixed(2);
  console.log(r.name,r.source,r.mode,s.n+"/"+s.total,r.mode==="rank"?
    "Top1/3/8 (%) "+[s.one,s.three,s.eight].map(k=>fmt(k===null?null:100*k)).join("/")+" 候选分 "+fmt(s.score):
    "净 CPM "+fmt(s.net)+" 字错率 (%) "+fmt(s.cer===null?null:s.cer*100));
  if(r.latency) console.log("引擎 P50/P95/P99 (ms)",...[r.latency.p50,r.latency.p95,r.latency.p99].map(fmt));
  return s;
}
function build(reports,collection=bank,output=index){
  reports.forEach(r=>B.validate(r,bank));
  fs.mkdirSync(dir,{recursive:true});
  const data=JSON.stringify({bank:collection,reports}).replaceAll("<","\\u003c");
  const result=local("page.html").replace("/*PROGRAM*/",()=>local("metrics.js")+"\nconst DATA="+data+";\n"+local("ui.js"));
  fs.mkdirSync(path.dirname(output),{recursive:true});
  fs.writeFileSync(output,result);
  console.log(output);
}
function serve(lan,file=index){
  const html=fs.readFileSync(file);
  const server=require("node:http").createServer((req,res)=>{
    if(!["/","/index.html"].includes(req.url)||!["GET","HEAD"].includes(req.method)){
      res.writeHead(404);res.end();return;
    }
    res.writeHead(200,{"Content-Type":"text/html; charset=utf-8","Cache-Control":"no-store","X-Content-Type-Options":"nosniff","X-Frame-Options":"DENY"});
    res.end(html);
  });
  server.on("error",e=>{
    console.error("无法启动本地服务，"+e.code+"。可直接打开生成的 HTML，或在允许监听 8765 端口的终端中运行。");
    process.exitCode=1;
  });
  server.listen(8765,lan?"0.0.0.0":"127.0.0.1",()=>{
    console.log("本机 http://127.0.0.1:8765/   Ctrl+C 停止");
    if(lan) for(const a of Object.values(os.networkInterfaces()).flat())
      if(a.family==="IPv4"&&!a.internal) console.log("同一网络的手机打开 http://"+a.address+":8765/");
  });
}
function main([cmd,...args]){
  const reports=files=>files.map(f=>JSON.parse(read(f)));
  if(cmd==="score"){
    const [input,name,out,interval]=args;
    if(!input||!name||!out) throw Error("score 引擎输出.jsonl 名称 报告.json [间隔毫秒]");
    const report=score(read(input).trim().split(/\r?\n/).map(JSON.parse),name,interval===undefined?null:Number(interval));
    describe(report);
    fs.writeFileSync(out,JSON.stringify(report,null,2));
  } else if(cmd==="build") build(reports(args));
  else if(cmd==="serve") serve(args.includes("--lan"));
  else if(cmd==="device"){
    const result=require("./device")(read(args[0]));
    console.log(JSON.stringify(result,null,2));
    if(result.failed.length)process.exitCode=2;
  } else if(cmd==="compare"){
    if(args.length!==2) throw Error("请指定两份 JSON 报告");
    const [a,b]=reports(args);
    const sa=describe(a),sb=describe(b);
    if(!B.comparable(a,b)) throw Error("设备、配置、题序或完成情况不一致，不做配对比较");
    console.table(Object.keys(sa.groups).map(g=>{const k=a.mode==="rank"?"one":"net";
      return {场景:g,指标:k==="one"?"首选率":"净 CPM",A:sa.groups[g][k].toFixed(3),B:sb.groups[g][k].toFixed(3)};}));
    if(a.mode==="rank"){
      for(let i=0;i<a.rows.length;i++){
        const x=a.rows[i],y=b.rows[i];
        if(x.rank!==y.rank) console.log(x.id,bank.rank.find(t=>t.id===x.id).target,x.rank||"未中","→",y.rank||"未中");
      }
    }
  } else throw Error("命令为 build [报告.json …] / serve [--lan] / score / compare A.json B.json / device 观察.tsv");
}
module.exports={bank,score,build,load,serve};
if(require.main===module) try{main(process.argv.slice(2));}catch(e){console.error(e.message);process.exitCode=1;}
