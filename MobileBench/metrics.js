// Shared by the offline mobile page and Node. Ranks are 1..8 or 0 for a miss.
// Missing or invalid observations are distinct from observed failures.
const Bench = (() => {
  const version = "zh-mobile-1";
  const count = s => Array.from(s.normalize("NFC")).length;
  const sum = xs => xs.reduce((a,b)=>a+b,0);
  const ratio = (a,b) => b ? a/b : null;
  function quantile(xs,p) {
    if (!xs.length) return null;
    return [...xs].sort((a,b)=>a-b)[Math.max(0, Math.ceil(xs.length*p)-1)];
  }
  function distance(a,b) {
    a=Array.from(a.normalize("NFC")); b=Array.from(b.normalize("NFC"));
    let row=Array.from({length:b.length+1},(_,i)=>i);
    for (let i=0; i<a.length; i++) {
      const next=[i+1];
      for(let j=0;j<b.length;j++)
        next.push(Math.min(next[j]+1,row[j+1]+1,row[j]+Number(a[i]!==b[j])));
      row=next;
    }
    return row[b.length];
  }
  function toNine(keys) {
    return keys.replace(/[a-z]/g,c=>"22233344455566677778889999"[c.charCodeAt(0)-97]);
  }
  function order(bank,mode,limit,seed) {
    const groups=new Map();
    for (const t of bank[mode]) {
      if (!groups.has(t.group)) groups.set(t.group,[]);
      groups.get(t.group).push(t);
    }
    const rand=()=>((seed=(Math.imul(seed,1664525)+1013904223)>>>0)/4294967296);
    function shuffle(a) {
      for(let i=a.length-1;i>0;i--){
        const j=Math.floor(rand()*(i+1));
        [a[i],a[j]]=[a[j],a[i]];
      }
      return a;
    }
    for(const block of groups.values()) shuffle(block);
    const result=[];
    while(result.length<bank[mode].length){
      for (const block of shuffle([...groups.values()])) if(block.length) result.push(block.pop());
    }
    return result.slice(0,limit);
  }
  function transcription(t,text,ms,deletes) {
    const length=count(text), edits=distance(t.target,text);
    return {id:t.id,ms:Math.round(ms),length,edits,deletes};
  }
  function summary(mode,rows,bank) {
    const tasks=new Map(bank[mode].map(t=>[t.id,t]));
    const groups=new Map(), seen=new Set();
    for(const r of rows){
      if(!tasks.has(r.id)||seen.has(r.id)) throw Error("题号重复或不存在");
      seen.add(r.id);
      const g=tasks.get(r.id).group;
      if(!groups.has(g)) groups.set(g,[]);
      groups.get(g).push(r);
    }
    function stats(block) {
      const xs=block.filter(r=>!r.skip);
      const n=xs.length, base={n,total:block.length,skips:block.length-n};
      if(mode==="rank"){
        const hit=k=>ratio(xs.filter(r=>r.rank>0&&r.rank<=k).length,n);
        for (const r of xs) if(!Number.isInteger(r.rank)||r.rank<0||r.rank>8) throw Error("候选排名无效");
        const known=xs.filter(r=>typeof r.visible==="boolean");
        return {...base,one:hit(1),three:hit(3),eight:hit(8),
          mrr:ratio(sum(xs.map(r=>r.rank?1/r.rank:0)),n),
          firstScreen:ratio(known.filter(r=>r.visible).length,known.length),
          score:n?60*hit(1)+25*hit(3)+15*hit(8):null};
      }
      let length=0,edits=0,time=0,correct=0,output=0;
      for(const r of xs) {
        const l=count(tasks.get(r.id).target);
        if(![r.ms,r.edits,r.length,r.deletes].every(x=>Number.isSafeInteger(x)&&x>=0)||
           !r.ms||r.length>256||r.edits<Math.abs(l-r.length)||r.edits>Math.max(l,r.length))
          throw Error("计时或字符数无效");
        length+=l; edits+=r.edits; time+=r.ms; output+=r.length;
        correct+=Math.max(0,l-r.edits);
      }
      const taps=xs.filter(r=>Number.isSafeInteger(r.taps)&&r.taps>0);
      return {...base,cpm:ratio(output*60000,time),net:ratio(correct*60000,time),
        cer:ratio(edits,length),exact:ratio(xs.filter(r=>!r.edits).length,n),
        deletes100:ratio(sum(xs.map(r=>r.deletes))*100,length),
        seconds50:quantile(xs.map(r=>r.ms/1000),.5),
        tapsPerChar:ratio(sum(taps.map(r=>r.taps)),sum(taps.map(r=>r.length))),tapSamples:taps.length};
    }
    const total=stats(rows);
    total.groups=Object.fromEntries([...groups].map(([k,v])=>[k,stats(v)]));
    if(mode==="rank"){
      const scores=Object.values(total.groups).map(g=>g.score);
      total.score=rows.length===tasks.size && !total.skips ? sum(scores)/scores.length : null;
    }
    total.complete=rows.length===tasks.size&&!total.skips;
    return total;
  }
  function validate(r,bank) {
    if(!r||r.version!==(bank.version||version)||!["copy","rank"].includes(r.mode)||!Array.isArray(r.rows)||
       !["phone","engine"].includes(r.source)||typeof r.name!=="string"||!r.rows.length)
      throw Error("报告版本或格式不匹配");
    return summary(r.mode,r.rows,bank);
  }
  function comparable(a,b) {
    if(a.source==="engine" && a.latency?.interval!==b.latency?.interval) return false;
    return ["version","mode","source","layout","device","network","learning","participant","hand"].every(k=>a[k]===b[k]) &&
      a.rows.length===b.rows.length && a.rows.every((r,i)=>r.id===b.rows[i].id&&!r.skip&&!b.rows[i].skip);
  }
  return {version,count,distance,quantile,toNine,order,transcription,summary,validate,comparable};
})();
if(typeof module!=="undefined") module.exports=Bench;
