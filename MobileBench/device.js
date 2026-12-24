// Independent field observations. Never infer physical keyboard events from DOM changes.
const {quantile}=require("./metrics");
const measures={
  wake_ms:"冷启动 ms",candidate_ms:"触键至候选可见 ms",commit_ms:"选词至上屏 ms",
  memory_mib:"键盘进程内存 MiB",battery_pct_30m:"30 分钟电量下降百分点",
  learn_trials:"新词升到首选所需次数",comfort_5:"舒适度 / 5",control_5:"可控性 / 5"
};
const checks={
  no_lost_text:"无丢字或重复上屏",no_crash:"无崩溃卡死",no_stuck:"切换应用后键盘可用",
  secret_safe:"测试敏感字段无误记",erase_ok:"清空学习有效",offline_ok:"离线可完成基本输入",
  readable:"大字号可读",accessible:"读屏可选词"
};
function audit(tsv){
  const values={};
  for(const line of tsv.split(/\r?\n/)){
    if(!line.trim()||line.startsWith("#"))continue;
    const [key,raw,...rest]=line.split("\t");
    if(!Object.hasOwn(measures,key)&&!Object.hasOwn(checks,key))throw Error("未知观察项 "+key);
    if(rest.length||values[key])throw Error("重复或格式错误 "+key);
    const data=(raw||"").trim();
    if(!data||data==="-"){values[key]=[];continue;}
    const nums=data.split(/\s+/).map(s=>/^\d+(\.\d+)?$/.test(s)?Number(s):NaN);
    for(const x of nums)if(!Number.isFinite(x) || (Object.hasOwn(checks,key)&&x!==0&&x!==1) ||
       (key.endsWith("_5")&&(!Number.isInteger(x)||x<1||x>5))||
       (key==="battery_pct_30m"&&x>100))throw Error("观察数值错误 "+key);
    values[key]=nums;
  }
  const result={failed:[],missing:[],metrics:{}};
  for(const [key,label] of Object.entries({...measures,...checks})){
    const a=values[key]||[];
    if(!a.length){result.missing.push(label);continue;}
    if(Object.hasOwn(checks,key)){
      const passed=a.filter(x=>x===1).length;
      result.metrics[label]={passed,total:a.length};
      if(passed<a.length)result.failed.push(label);
    }else result.metrics[label]={n:a.length,p50:quantile(a,.5),p95:quantile(a,.95)};
  }
  return result;
}
module.exports=audit;
module.exports.labels={...measures,...checks};
