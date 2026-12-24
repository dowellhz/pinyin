"use strict";
const {bank,reports}=DATA;
const $=id=>document.getElementById(id);
const escapeHTML=v=>String(v??"").replace(/[&<>"']/g,x=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[x]));
const pct=x=>x==null?"—":(x*100).toFixed(1)+"%";
const fixed=x=>x==null?"—":x.toFixed(1);
const metric=(label,value)=>'<div class="metric"><small>'+label+'</small><b>'+value+'</b></div>';
const buttons=(choices,fn)=>choices.forEach(([id,f])=>{if($(id))$(id).onclick=f;});
let active=null, mode="copy", settings={name:"",device:"",participant:"P01",seed:"42"};
const version=bank.version||Bench.version;
const saved="mobile-bench-"+version;
const rounds=bank.split?Array.from({length:bank.rank.length/40},(_,i)=>"第 "+(i+1)+" 轮 · 40 题"):[];
try {
  const prior=JSON.parse(localStorage.getItem(saved)||"[]");
  for(const r of prior){Bench.validate(r,bank);if(r.source==="phone") reports.push(r);}
} catch {}
function persist(){
  try{localStorage.setItem(saved,JSON.stringify(reports.filter(r=>r.source==="phone")));return true;}catch{return false;}
}
function show(html) {
  $("app").innerHTML=html;
  window.scrollTo(0,0);
}
const header='<header><strong class="logo"><b>指</b>指间</strong><small>中文手机输入法评测　'+(bank.split?(bank.split==="dev"?"v2 开发集":"v2 留出集"):"v1")+'</small></header>';
function choose(id,label,options){
  return '<label>'+label+'<select id="'+id+'">'+options.map(v=>'<option '+(settings[id]===v?'selected':'')+'>'+v+'</option>').join("")+'</select></label>';
}
function input(id,label,placeholder){
  return '<label>'+label+'<input id="'+id+'" value="'+escapeHTML(settings[id])+'" maxlength="48" autocomplete="off" placeholder="'+placeholder+'"></label>';
}
function home(next=mode){
  mode=next;
  active=null;
  const rank=mode==="rank";
  const nav='<nav>'+[["copy","抄写测速"],["rank","候选排名"],["reports","报告 · "+reports.length]].map(([id,label])=>
    '<button id="'+id+'" class="'+(id===mode?'on':'')+'">'+label+'</button>').join("")+'</nav>';
  show(header+nav+(mode==="reports"?archive():`
    <div class="intro"><h1>${rank?"想要的词，排在第几？":"用自己的键盘，抄一段话。"}</h1>
    <div class="hint">${rank?"按指定拼音输入，观察目标的完整候选排名。无需选词，前八以外记未中。":"自然打字，照常选词和修改。统计净速度、字错率和删除事件。请勿粘贴、使用语音或外接键盘。"}</div></div>
    <section><div class="grid">
      ${input("name","输入法与版本","例如 系统拼音 18.0")}
      ${input("device","手机型号与系统","型号 / 系统版本")}
      ${choose("layout","键盘布局",["全键","九宫格"])}
      ${choose("network","联网状态",["联网","离线"])}
      ${choose("learning","使用历史",["日常使用","新配置"])}
      ${choose("hand","握持方式",["双手","单手"])}
      ${choose("size","题量",rank?(bank.split?[...rounds,"完整 "+bank.rank.length+" 题"]:["体验 16 题","完整 80 题"]):["体验 5 题","完整 20 题"])}
      ${input("participant","参与者代号","P01")}
      ${input("seed","题序种子","42")}
    </div><div id="message" role="status"></div>
    <button class="wide primary" id="start">准备第一题</button></section>
    <details><summary>测试规则与隐私</summary>
      <p>同一台手机、同一人、同一题序和联网状态下对比。先熟悉键盘，再做完整测试。多人测试交替安排键盘顺序。</p>
      <p>抄写从点“开始计时”至最后一次文本变化，含读题和唤起键盘的时间。删除事件不等于退格触键。切走页面的题目需要重测。</p>
      <p>候选按完整输入计。先手打题目给的上文并确认，再按指定键序，观察候选，必要时展开。不要因某键盘不支持简拼而跳题。完整 ${bank.rank.length} 题才出候选分。${bank.split?"分轮时使用同一种子，按轮次完成，逐轮导出 JSON 后合并评分。学习题需要反复确认目标。":""}</p>
      <p>本页不联网提交，不读取系统键盘或剪贴板。只保存测试配置、题号和统计结果。输入法自己的云端行为由其设置决定。请勿输入个人信息。</p>
    </details>`));
  buttons([["copy",()=>home("copy")],["rank",()=>home("rank")],["reports",()=>home("reports")],["start",start]]);
  if(mode==="reports") bindArchive();
}
function start(){
  for(const id of ["name","device","participant","seed","network","learning","layout","hand","size"]) settings[id]=$(id).value.trim();
  if(!settings.name||!settings.device||!settings.participant||!/^\d{1,9}$/.test(settings.seed)){
    $("message").textContent="请填写输入法、设备、代号和 1 至 9 位数字种子。";return;
  }
  const block=rounds.indexOf(settings.size);
  const all=Bench.order(bank,mode,bank[mode].length,Number(settings.seed));
  const order=block<0?all.slice(0,Number(settings.size.match(/\d+/)[0])):all.slice(block*40,block*40+40);
  active={order,report:{version,source:"phone",mode,...settings,date:new Date().toISOString(),rows:[]}};
  ready();
}
function ready(){
  const {order,report:r}=active,i=r.rows.length;
  if(i===order.length) return finish();
  const t=order[i];
  show(header+`<section><div class="line"><span class="tag">${t.group}</span><small>第 ${i+1} / ${order.length} 题</small></div>
    <progress value="${i}" max="${order.length}"></progress><h2>${escapeHTML(r.name)}</h2>
    <p>${mode==="copy"?"点下方按钮后显示原句。完成选词后再点提交。":"按给出的键序连续输入。若有上文，请先手动输入上文并上屏。以实际候选栏为准。"}</p>
    <small>${r.layout} · ${r.network} · ${r.hand} · 可在此休息</small>
    <button class="wide primary" id="go">${mode==="copy"?"开始计时":"显示题目"}</button></section>
    <button id="exit" class="link">${i?"提前结束并保留已测题":"取消本轮"}</button>`);
  $("go").onclick=trial;
  $("exit").onclick=()=>i?finish():home();
}
function trial(){
  const {order,report:r}=active,i=r.rows.length,t=order[i],rank=r.mode==="rank";
  const key=r.layout==="九宫格"?Bench.toNine(t.keys||""):t.keys;
  show(`<div class="trial">
    <div class="line"><small>${t.group} · ${i+1} / ${order.length}</small><button id="skip" class="link">跳过</button></div>
    <progress value="${i}" max="${order.length}"></progress>
    ${t.context?'<small>先输入并确认「'+t.context+'」，再打下面的键序</small>':""}
    <div class="prompt">${rank?"目标　":""}${escapeHTML(t.target)}</div>
    ${rank?'<div class="keys">'+key+'</div>':""}
    <textarea rows="1" id="box" aria-label="输入区" autocomplete="off" autocapitalize="off" spellcheck="false" placeholder="在这里输入"></textarea>
    <div role="status" id="message"></div>
    ${rank?`<label class="check"><input id="visible" type="checkbox">目标在首屏可见（首位自动计入）</label>
    <div class="matrix">${Array.from({length:8},(_,k)=>'<button id="n'+(k+1)+'">'+(k+1)+'</button>').join("")}</div>
    <div class="line"><small>点完整候选的排名</small><button id="miss">前八未中</button></div>`:
    '<button id="done" class="wide primary">提交本句</button><small>按原句输入，包括空格和标点。允许带错提交。</small>'}
    <div><button class="link" id="retry">本题重测</button></div></div>`);
  const box=$("box"),msg=$("message");
  let composing=false,invalid=false,last=0,deletes=0,changed=false,ended=false;
  function invalidate(reason){invalid=true;msg.textContent=reason+"，请点本题重测。";}
  const start=performance.now();
  box.oncompositionstart=()=>{composing=true;changed=true;};
  box.oncompositionend=()=>{composing=false;last=performance.now();};
  box.onbeforeinput=e=>{if(/paste|drop/i.test(e.inputType)){e.preventDefault();invalidate("检测到粘贴或拖入");}};
  box.onpaste=box.ondrop=e=>{e.preventDefault();invalidate("不接受粘贴或拖入");};
  box.oninput=e=>{
    if(/paste|drop/i.test(e.inputType)) invalidate("本题输入方式不符合要求");
    if(e.inputType?.startsWith("delete")&&!e.isComposing) deletes++;
    last=performance.now();changed=true;
  };
  document.onvisibilitychange=()=>{if(document.hidden) invalidate("页面切到后台");};
  function leave(){document.onvisibilitychange=null;ended=true;box.value="";}
  function save(row){if(ended)return;leave();r.rows.push(row);ready();}
  $("skip").onclick=()=>save({id:t.id,skip:true});
  $("retry").onclick=()=>{leave();ready();};
  if(rank){
    for(let k=0;k<=8;k++){
      const btn=$(k?"n"+k:"miss");
      btn.onpointerdown=e=>e.preventDefault();
      btn.onclick=()=>{
        if(invalid)return;
        if(!changed&&!box.value.length){msg.textContent="请先在输入区按题目输入。";return;}
        if(!k&&$("visible").checked){msg.textContent="已勾选首屏可见，请核对候选排名。";return;}
        const row={id:t.id,rank:k,visible:k===1||$("visible").checked};
        if(!bank.split||!t.id.startsWith("J")) return save(row);
        if(k===1) return save({...row,trials:0});
        leave();
        show(header+`<section><small>学习测试 · 初次${k?"第 "+k+" 位":"未中"}</small>
          <h2>${escapeHTML(t.target)}</h2><div class="keys">${key}</div>
          <p>在下方重新输入并确认目标，可分字选。清空后用同一键序重打。记录首次升到首位之前确认目标的次数，最多 5 次。</p>
          <textarea id="learn" aria-label="重复输入" autocomplete="off" spellcheck="false"></textarea>
          <div class="matrix">${[1,2,3,4,5].map(n=>'<button id="l'+n+'">'+n+' 次</button>').join("")}</div>
          <button class="wide" id="l6">五次后仍未首选或无法组成</button>
          <button class="link" id="lskip">跳过此题</button></section>`);
        function recordLearning(entry){
          $("learn").value="";
          r.rows.push(entry);
          ready();
        }
        for(let n=1;n<=6;n++) $("l"+n).onclick=()=>recordLearning({...row,trials:n});
        $("lskip").onclick=()=>recordLearning({id:t.id,skip:true});
      };
    }
  } else {
    $("done").onpointerdown=e=>e.preventDefault();
    $("done").onclick=()=>{
      if(invalid)return;
      if(composing){msg.textContent="请先完成选词。";return;}
      if(!last||!box.value.length){msg.textContent="请先输入文字。";return;}
      if(Bench.count(box.value)>256){invalidate("输入过长");return;}
      const row=Bench.transcription(t,box.value,Math.max(1,last-start),deletes);
      leave();
      show(header+`<section><h2>已完成第 ${i+1} 题</h2><div class="pair">${metric("用时 · 秒",fixed(row.ms/1000))}${metric("编辑距离",row.edits)}</div>
      <p class="hint">如有旁观计数，可补充实际触键总数，包括选词和退格。没有记录请留空。</p>
      <input aria-label="实际触键" type="number" inputmode="numeric" id="taps" placeholder="可选，实际触键总数" min="1">
      ${bank.split?`<label>一次完整上屏且正确<select id="once"><option>未观察</option>${row.edits?"":"<option>是</option>"}<option>否</option></select></label>
      <label>额外操作次数（翻页、切换、退格和修正）<input type="number" min="0" id="extra" placeholder="未观察请留空"></label>
      <small id="error"></small>`:""}
      <button class="wide primary" id="next">${i+1===order.length?"查看报告":"下一题"}</button></section>`);
      $("next").onclick=()=>{const n=Number($("taps").value);if(Number.isSafeInteger(n)&&n>0)row.taps=n;
        if(bank.split){
          const x=$("extra").value;
          if($("extra").validity?.badInput || (x&&(!Number.isSafeInteger(Number(x))||Number(x)<0))){
            $("error").textContent="请填写非负整数";return;
          }
          if(x) row.extra=Number(x);
          if($("once").value!=="未观察") row.once=$("once").value==="是";
        }
        r.rows.push(row);ready();};
    };
  }
  box.focus({preventScroll:true});
}
function finish(){
  const r=active.report;
  reports.push(r);active=null;
  const savedOK=persist();
  detail(reports.length-1);
  if(!savedOK) $("note").textContent="无法写入浏览器本地存储，请在关闭前导出。";
}
function caption(r){
  return (r.source==="phone"?"手机手测 · "+r.layout:"Mac 引擎 · 非手机实测")+" · "+(r.mode==="copy"?"抄写":"候选")+(bank.split&&r.size?" · "+r.size:"");
}
function archive(){
  return `<section><h2>本地报告</h2><p class="hint">仅在此浏览器保存。换机时导出 JSON，可导入另一台设备查看。</p>
    <label style="display:block;margin:10px 0" class="file" for="importer">导入 JSON 报告</label><input id="importer" type="file" style="display:none" accept=".json" multiple>
    <div id="message" role="status"></div>
    ${reports.length?reports.map((r,i)=>{
      const s=Bench.validate(r,bank);
      return '<div class="item"><small>'+escapeHTML(caption(r))+' · 有效 '+s.n+' 题</small><div class="line"><b>'+
        escapeHTML(r.name)+'</b><button class="link" id="view'+i+'">查看 ›</button></div>'+
        (r.mode==="copy"?"净 CPM "+fixed(s.net):"首选 "+pct(s.one)+"　前八 "+pct(s.eight))+'</div>';
    }).reverse().join(""):'<p>完成一轮测试后可在这里查看结果。</p>'}</section>
    ${reports.length>1?`<section><h2>同条件对比</h2><p class="hint">测试模式、设备、参与者、键盘布局、题目和顺序等必须一致。</p>
      ${["A","B"].map((id,i)=>'<label>'+id+'<select id="'+id+'">'+reports.map((r,k)=>'<option value="'+k+'" '+(k===reports.length-2+i?'selected':'')+'>'+escapeHTML(r.name+" · "+caption(r))+'</option>').join("")+'</select></label>').join("")}
      <button id="compare" class="primary wide">对比两份报告</button><div id="diff"></div></section>`:""}`;
}
function bindArchive(){
  reports.forEach((_,i)=>$("view"+i).onclick=()=>detail(i));
  $("importer").onchange=async e=>{
    const incoming=[];
    try {
      for(const file of e.target.files){
        if(file.size>1024*1024) throw Error("报告超过 1 MiB");
        const r=JSON.parse(await file.text());
        Bench.validate(r,bank);incoming.push(r);
      }
      reports.push(...incoming);persist();home("reports");
    } catch(err){$("message").textContent="无法导入，请选择本程序导出的 JSON。";}
  };
  if($("compare")) $("compare").onclick=()=>{
    const a=reports[$("A").value],b=reports[$("B").value];
    if(a===b||!Bench.comparable(a,b)) {
      $("diff").textContent="无法配对。请选择两份不同且测试配置、题序一致、没有跳过题目的报告。";return;
    }
    const x=Bench.validate(a,bank),y=Bench.validate(b,bank), rank=a.mode==="rank";
    const line=(label,m,n)=>'<div class="line item"><span>'+escapeHTML(label)+'</span><strong>'+m+' → '+n+'</strong></div>';
    $("diff").innerHTML='<h3>结果　A → B</h3>'+
      (rank?line("首选率",pct(x.one),pct(y.one))+line("前八命中率",pct(x.eight),pct(y.eight)):
      line("净 CPM",fixed(x.net),fixed(y.net))+line("字错率",pct(x.cer),pct(y.cer)))+
      '<small>分组 · '+(rank?"首选率":"净 CPM")+'</small>'+
      Object.keys(x.groups).map(g=>line(g,rank?pct(x.groups[g].one):fixed(x.groups[g].net),rank?pct(y.groups[g].one):fixed(y.groups[g].net))).join("");
  };
}
function download(body,type,file){
  const a=document.createElement("a");
  a.href=URL.createObjectURL(new Blob([body],{type}));
  a.download=file;document.body.append(a);a.click();a.remove();
  setTimeout(()=>URL.revokeObjectURL(a.href),30000);
}
function detail(i){
  const r=reports[i],s=Bench.validate(r,bank),rank=r.mode==="rank";
  const columns=rank?["id","group","keys","context","target","rank","visible","first","consumed","trials","skip"]:["id","group","target","ms","length","edits","deletes","taps","extra","once","skip"];
  const rows=r.rows.map(item=>({...bank[r.mode].find(t=>t.id===item.id),...item}));
  const fields=rank?[["首选命中",pct(s.one)],["前 3 命中",pct(s.three)],["前 8 命中",pct(s.eight)],["MRR@8",s.mrr?.toFixed(3)??"—"],
    [r.source==="engine"?"按键计算 P95":"首屏可见率",r.source==="engine"?(r.latency?fixed(r.latency.p95)+" ms":"—"):pct(s.firstScreen)],[bank.split?"候选分 · 非综合分":"候选分 / 100",fixed(s.score)]]:
    [["净 CPM",fixed(s.net)],["最终字错率",pct(s.cer)],["完全正确",pct(s.exact)],["原始 CPM",fixed(s.cpm)],["删除事件 / 百字",fixed(s.deletes100)],["触键 / 字 · "+s.tapSamples+" 题",fixed(s.tapsPerChar)]];
  show(header+`<button class="link" id="back">‹ 全部报告</button>
  <section><small>${escapeHTML(caption(r))}</small><h1>${escapeHTML(r.name)}</h1>
    <p class="hint">${r.source==="phone"?escapeHTML([r.device,r.participant,r.hand,r.network,r.learning,r.date?.slice?.(0,10)].join(" · ")):"本地代码和词库的逐键回放。耗时不含触摸、屏幕刷新和选词。"}
    </p><div class="line"><strong>有效 ${s.n} / ${bank[r.mode].length} 题</strong><span class="tag">${s.complete?"完整测试":"部分结果"} · 跳过 ${s.skips}</span></div>
    <p id="note" class="warn">${!s.complete?"未完成全套，指标只计算有效题目，不能用于正式排名。":""}</p>
    <div class="pair">${fields.map(f=>metric(...f)).join("")}</div>
    <p class="hint">${rank?"候选分按 "+(bank.split?"10":"8")+" 组等权。各组得分为 60 × 首选率 + 25 × 前三率 + 15 × 前八率。":"净 CPM 按每题目标字符数减编辑距离，最低为零，再除以总分钟数。删除事件来自网页，无法统计键盘内部的纠正。"}</p>
    <div class="action"><button id="json" class="primary">导出 JSON</button><button id="csv">明细 CSV</button></div>
  </section>
  <section><h2>${rank?"分组首选率":"分组净 CPM"}</h2>${Object.entries(s.groups).map(([name,g])=>{
    const v=rank?g.one:g.net;
    const width=rank?v*100:100*v/Math.max(1,...Object.values(s.groups).map(g=>g.net));
    return '<div class="bar"><span>'+escapeHTML(name)+' <small>×'+g.n+'</small></span><div class="track"><div class="fill" style="width:'+width+'%"></div></div><span>'+(rank?pct(v):fixed(v))+'</span></div>';
  }).join("")}</section>
  <details><summary>逐题明细 · ${s.total} 题</summary>${rows.map(t=>'<div class="item"><small>'+escapeHTML(t.id+" · "+t.group)+'</small><br>'+escapeHTML(t.target)+'　'+(t.skip?"跳过":rank?
  (t.rank?"第 "+t.rank+" 位":"前八未中")+'<div class="hint">'+escapeHTML((t.context||"")+" "+t.keys+(t.first?"　首选 "+t.first:""))+'</div>':fixed(t.ms/1000)+' 秒 · 编辑距离 '+t.edits)+'</div>').join("")}</details>
  <button id="again" class="primary wide">新一轮测试</button>
  ${r.source==="phone"?'<button class="link" id="remove">删除此报告</button>':""}`);
  $("back").onclick=()=>home("reports");
  $("again").onclick=()=>home(r.mode);
  if($("remove")) $("remove").onclick=()=>{if(confirm("删除本地的这份报告？")){reports.splice(i,1);persist();home("reports");}};
  const base="指间-"+r.mode+"-"+(bank.split?bank.split+"-"+String(r.size).replace(/[^0-9]/g,"")+"-":"")+Date.now();
  $("json").onclick=()=>download(JSON.stringify(r,null,2),"application/json",base+".json");
  $("csv").onclick=()=>{
    const quote=x=>'"'+String(x??"").replace(/^[=+@-]/,"'$&").replaceAll('"','""')+'"';
    download("\ufeff"+[columns,...rows.map(t=>columns.map(k=>t[k]))].map(row=>row.map(quote).join(",")).join("\r\n"),"text/csv;charset=utf-8",base+".csv");
  };
}
home();
