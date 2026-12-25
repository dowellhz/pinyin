"use strict";
const fs=require("node:fs"),path=require("node:path"),crypto=require("node:crypto");
const {execFileSync}=require("node:child_process");
const {bank}=require("./score"),{score}=require("../bench");
const digest=file=>crypto.createHash("sha256").update(fs.readFileSync(file)).digest("hex");
const pct=x=>x==null?"—":(100*x).toFixed(2)+"%";
const lines=xs=>xs.map(x=>JSON.stringify(x)+"\n").join("");

function questions(split,external){
  if(!external)return bank(split).rank;
  const [header,...rows]=fs.readFileSync(external,"utf8").trimEnd().split(/\r?\n/);
  if(header!=="id\tgroup\tcontext\tkeys\ttarget"||!rows.length)throw Error("需使用五列外部题库");
  const ids=new Set();
  return rows.map(line=>{
    const [id,group,context,keys,target,...more]=line.split("\t");
    if(!id||ids.has(id)||!group||!target||more.length||!/^[a-z]{1,63}$/.test(keys))throw Error("题库格式错误或重复题号 "+id);
    ids.add(id);
    return {id,group,context,keys,target};
  });
}

function evaluate(tasks,records,name,delay){
  const n=tasks.length;
  if(records.length!==n||records.some((r,i)=>r.id!==tasks[i].id||typeof r.handled!=="boolean"||
       typeof r.commit!=="string"||typeof r.remaining!=="string"))throw Error(name+" 输出缺题、错序或格式不符");
  const all=field=>records.every(r=>r[field]!=null);
  for(const key of ["candidates","times"])if(!all(key)&&records.some(r=>r[key]!=null))throw Error("部分题目缺少 "+key);
  const ranked=all("candidates");
  const data=score(records.map(r=>({...r,candidates:ranked?r.candidates:[]})),name,delay,tasks);
  const rows=records.map((r,i)=>({
    id:r.id,commit:r.commit,remaining:r.remaining,handled:r.handled,
    correct:r.handled&&!r.remaining&&r.commit.normalize("NFC")===tasks[i].target.normalize("NFC"),
    rank:ranked?data.rows[i].rank:null
  }));
  function counts(xs){
    const rate=fn=>xs.filter(fn).length/xs.length;
    const top=k=>ranked?rate(x=>x.rank>0&&x.rank<=k):null;
    return {n:xs.length,space:rate(x=>x.correct),partial:xs.filter(x=>x.remaining).length,
      top1:top(1),top3:top(3),top8:top(8),second:ranked?xs.filter(x=>x.rank===2).length:null};
  }
  const groups=new Map();
  tasks.forEach((t,i)=>{if(!groups.has(t.group))groups.set(t.group,[]);groups.get(t.group).push(rows[i]);});
  return {name,...counts(rows),latency:data.latency,groups:Object.fromEntries([...groups].map(([g,xs])=>[g,counts(xs)])),rows};
}

function run([dir,delay,local,external,...flags]){
  const work=path.join(dir,"work"),probe=path.join(work,"probe");
  let split="dev",mac=[];
  const engines=[["轻拼·智能",probe,"smart"],["轻拼·基础",probe,"base"]];
  for(let i=0;i<flags.length&&flags[i];i+=2){
    const value=flags[i+1];
    if(flags[i]==="--adapter"){
      const at=value.indexOf("=");
      if(at<1||!value.slice(at+1))throw Error("--adapter 需指定 名称=可执行文件");
      engines.push([value.slice(0,at),path.resolve(value.slice(at+1))]);
    }else if(flags[i]==="--isolated-mac")mac=value.split(",");
    else if(flags[i]==="--split")split=value;
    else throw Error("不支持的参数 "+flags[i]);
  }
  delay=Number(delay);
  const all=questions(split,external);
  // A prefilled document is not a previous IME commit. Compare standalone tasks only.
  const tasks=all.filter(t=>!t.context);
  if(!tasks.length)throw Error("缺少无上文题目");
  const request=lines(tasks.map(({id,keys})=>({id,keys,delay})));
  fs.writeFileSync(path.join(dir,"requests.jsonl"),request);
  if(mac.length){
    const tool=path.join(work,"mac");
    execFileSync("swiftc",["-module-cache-path",path.resolve("build/headless/modules"),
      "MobileBench/MacReplay.swift","-o",tool],{stdio:"inherit"});
    execFileSync(tool,["--check",...mac],{stdio:"inherit"});
    for(const key of mac)engines.push(["macOS·"+key,tool,key]);
  }
  if(new Set(engines.map(e=>e[0])).size!==engines.length)throw Error("被测引擎重名");
  const settings={bank:external?"external":split,tasks:tasks.length,excludedContext:all.length-tasks.length,
    delay,localDictionary:local==="1",dictionary:digest(path.join(work,"Resources/words.bin")),
    model:digest(path.join(work,"Resources/Smart/lm.qpc")),input:digest(path.join(dir,"requests.jsonl"))};
  fs.writeFileSync(path.join(dir,"settings.json"),JSON.stringify(settings,null,2));
  console.log("无上文题",tasks.length,"排除上下文题",settings.excludedContext,"额外键间隔",delay,"ms");
  const results=[];
  for(const [name,file,mode] of engines){
    const i=results.length;
    console.log("正在回放",name);
    const output=execFileSync(file,mode ? (file===probe ? [work,mode] : ["--isolated-desktop",mode]) : [],{input:request,encoding:"utf8",stdio:["pipe","pipe","inherit"],
      maxBuffer:64*1024*1024,timeout:180000+tasks.reduce((s,t)=>s+t.keys.length*(delay+100),0)});
    fs.writeFileSync(path.join(dir,i+".jsonl"),output);
    const result=evaluate(tasks,output.trim().split(/\r?\n/).map(JSON.parse),name,delay);
    results.push(result);
    console.log(name,"一次空格",pct(result.space),"前三",pct(result.top3),"前八",pct(result.top8),
      "残留",result.partial,"按键 P95",result.latency?.p95.toFixed(2)??"—","ms");
  }
  const pairs=[];
  for(const [i,a] of results.entries())for(const b of results.slice(i+1)){
    const onlyA=a.rows.filter((x,k)=>x.correct&&!b.rows[k].correct).length;
    const onlyB=a.rows.filter((x,k)=>!x.correct&&b.rows[k].correct).length;
    pairs.push({a:a.name,b:b.name,onlyA,onlyB});
    console.log(a.name,"对比",b.name,"仅前者正确",onlyA,"仅后者正确",onlyB);
  }
  fs.writeFileSync(path.join(dir,"summary.json"),JSON.stringify({settings,results,pairs},null,2));
  const table=[["题号","场景","拼音","目标",...results.flatMap(r=>["上屏","残留","命中","名次"].map(k=>r.name+" "+k))]];
  tasks.forEach((t,i)=>table.push([t.id,t.group,t.keys,t.target,...results.flatMap(r=>{
    const x=r.rows[i];return [x.commit,x.remaining,Number(x.correct),x.rank];
  })]));
  const quote=s=>'"'+String(s??"").replace(/^[\s=+@-]/,"'$&").replaceAll('"','""')+'"';
  fs.writeFileSync(path.join(dir,"逐题.csv"),"\ufeff"+table.map(row=>row.map(quote).join(",")).join("\r\n"));
  console.log("报告",path.join(dir,"summary.json"));
}
module.exports={evaluate,questions};
if(require.main===module)try{run(process.argv.slice(2));}catch(e){console.error(e.message);process.exitCode=1;}
