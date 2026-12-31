#!/usr/bin/env node
"use strict";
const fs=require("node:fs"),path=require("node:path");
const v1=require("../bench");
const {bank,engine,phone,weights}=require("./score");
const read=file=>fs.readFileSync(file,"utf8");
const root=path.join(__dirname,"../../build/bench2");
const page=split=>path.join(root,split==="dev"?"MobileBench1000.html":"MobileBench1000-Holdout.html");
const pct=x=>(x*100).toFixed(2)+"%";

function publish(data,results,out){
  const [a,b]=results;
  if(b&&(a.version!==b.version||a.source!==b.source||a.latency?.interval!==b.latency?.interval||
      JSON.stringify(a.settings)!==JSON.stringify(b.settings))) throw Error("两组测试条件不一致");
  fs.mkdirSync(out,{recursive:true});
  const input={tasks:data.rank,split:data.split,weights,results};
  const html=read(path.join(__dirname,"report.html")).replace("/*DATA*/",()=>JSON.stringify(input).replaceAll("<","\\u003c"));
  fs.writeFileSync(path.join(out,"对比报告.html"),html);
  const columns=["题号","场景","类型","上文","键序","目标",...results.flatMap((_,i)=>
    ["初始名次","首选文本","首选消耗键数","学习次数"].map(s=>(i?"B ":"A ")+s))];
  const csv=data.rank.map((t,i)=>[t.id,t.group,t.kind,t.context,t.keys,t.target,...results.flatMap(r=>{
    const x=r.rows[i];return [x.rank,x.first,x.consumed,x.trials];
  })]);
  const quote=x=>'"'+String(x??"").replace(/^[\s=+@-]/,"'$&").replaceAll('"','""')+'"';
  fs.writeFileSync(path.join(out,"逐题.csv"),"\ufeff"+[columns,...csv].map(xs=>xs.map(quote).join(",")).join("\r\n"));
  for(const [i,r] of results.entries()){
    fs.writeFileSync(path.join(out,i?"B.json":"A.json"),JSON.stringify(r,null,2));
    console.log(r.name,"首选 / 前三 / 前八",...[r.stats.one,r.stats.three,r.stats.eight].map(pct),
      "语境成对",r.both+"/"+r.pairs,"已测得分",r.subtotal.toFixed(2)+"/"+r.coverage,
      r.veto.length?"触发红线 "+r.veto.join("、"):r.total==null?"未出综合分":"综合分 "+r.total.toFixed(2));
  }
  console.log(path.join(out,"对比报告.html"));
}

function main([cmd,...args]){
  if(cmd==="engine"||cmd==="versions"){
    const [dir=root,delay="5"]=args,data=bank("dev");
    const versions=cmd==="versions";
    const files=versions?["before","after"]:["base","smart"];
    const names=versions?["字在 · 优化前","字在 · 优化后"]:["字在 · 智能排序关闭","字在 · 智能排序开启"];
    const results=files.map((key,i)=>{
      const records=read(path.join(dir,key+".jsonl")).trim().split(/\r?\n/).map(JSON.parse);
      return engine(data,records,names[i],Number(delay));
    });
    publish(data,results,path.join(dir,versions?"versions":"out"));
  }else if(cmd==="build"||cmd==="serve"){
    const split=args[0]||"dev";
    v1.build([],bank(split),page(split));
    if(cmd==="serve")v1.serve(args.includes("--lan"),page(split));
  }else if(cmd==="phone"){
    const [split,...folders]=args,data=bank(split);
    if(!folders.length||folders.length>2)throw Error("请提供一或两个手机报告目录");
    const results=folders.map(dir=>{
      const reports=fs.readdirSync(dir).filter(f=>f.endsWith(".json")).map(f=>JSON.parse(read(path.join(dir,f))));
      const file=path.join(dir,"device.tsv");
      return phone(data,reports,fs.existsSync(file)?read(file):"");
    });
    publish(data,results,path.join(root,"phone-"+split+"-"+folders.length));
    if(results.some(x=>x.veto.length))process.exitCode=2;
  }else throw Error("可用命令为 build / serve / engine / versions / phone，详见 README.md");
}
module.exports={publish};
if(require.main===module)try{main(process.argv.slice(2));}catch(e){console.error(e.message);process.exitCode=1;}
