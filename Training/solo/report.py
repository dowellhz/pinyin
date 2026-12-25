"""Create an offline, aggregate-only report from the frozen, independently verified trial."""
from __future__ import annotations
import argparse
from html import escape
from pathlib import Path
import statistics

from .measure import ROOT, FINAL, describe, read, sha, paths
from .keystrokes import verify
from .verdict import verdict

LABELS={"ms":"水杉 8M","eight":"轻拼 8M · INT8","sixteen":"轻拼 16M · INT8",
        "four":"轻拼 16M · INT4","tiny":"轻拼 8M · INT4","hybrid":"水杉 + 辅助模型"}
ORDER=["ms","hybrid","tiny","eight","four","sixteen"]
PANELS={"general":"通用","strict":"未见完整拼音","hom":"同音双字词"}
STYLE="""
*{box-sizing:border-box}body{margin:0;background:#f5f6f3;color:#252d2a;font:15px/1.7 system-ui,sans-serif}
main{max-width:1100px;margin:auto;padding:40px 24px 60px} h1,h2,p{margin:0 0 12px}
h1{font-size:clamp(24px,4vw,34px);letter-spacing:-.04em}h2{font-size:19px;margin-top:28px}
header{border-top:4px solid #366856;padding-top:18px}small,.note{color:#56635d;font-size:14px}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(195px,1fr));gap:10px;margin:18px 0 26px}
.card,.tab,.scroll,details{background:white;border:1px solid #dfe5df;border-radius:12px}
.card{padding:16px}.card b{display:block;font-size:25px;font-weight:580;color:#285d49}
.tab{padding:16px;margin-top:10px}input[type=radio]{position:absolute;opacity:0}
label{display:inline-block;padding:5px 13px;border-radius:20px;color:#344c42;cursor:pointer}
input:checked+label{background:#305c4f;color:white} input:focus-visible+label{outline:3px solid #ce9941}
.tab{display:none}#general:checked~.general,#strict:checked~.strict,#hom:checked~.hom{display:block}
.scroll{overflow:auto;margin-bottom:12px}.tab .scroll{border:0}
table{border-collapse:collapse;width:100%;white-space:nowrap;font-size:14px;font-variant-numeric:tabular-nums}
th,td{padding:11px 12px;text-align:right;border-bottom:1px solid #e8ece9}th{color:#526059;font-weight:500}
td:first-child,th:first-child{text-align:left}tr:last-child td{border:0}.primary{background:#e5f2eb;font-weight:600}
.bar{width:120px;display:inline-block;background:#edf0eb;height:7px;border-radius:5px;overflow:hidden;margin-right:8px}
.bar i{display:block;background:#759989;height:100%}.primary i{background:#286149}
details{margin:14px 0;padding:14px 16px}summary{cursor:pointer;font-weight:600}code{overflow-wrap:anywhere}
@media print{.tab{display:block}label{display:none}.scroll{overflow:visible}table{font-size:10px}th,td{padding:4px}.bar{display:none}}
@media(max-width:620px){main{padding:24px 12px}.grid{grid-template-columns:repeat(2,1fr)}.card,.tab{padding:10px}.card b{font-size:20px}.bar{display:none}label{font-size:14px;padding:5px 9px}}
"""


def table(headers,entries,primary):
    lines=['<div class="scroll"><table><thead><tr>']
    lines.extend('<th>'+escape(title)+'</th>' for title in headers)
    lines.append('</tr></thead><tbody>')
    for k,row in entries:
        lines.append('<tr class="primary">' if k==primary else '<tr>')
        lines.append('<td>'+escape(LABELS[k])+'</td>')
        lines.extend('<td>'+str(v)+'</td>' for v in row)
        lines.append('</tr>')
    return ''.join(lines)+'</tbody></table></div>'


def bar(pct):
    return (f'<span class="bar" aria-hidden="true"><i style="width:{pct:.3f}%"></i></span>'
            f'{pct:.2f}%')


def interval(values):
    return " 至 ".join(f"{z:+.2f}" for z in values)


def pair(report,left,right):
    """Return the requested direction of a pre-computed, paired comparison."""
    if left+"_vs_"+right in report:
        return report[left+"_vs_"+right]
    values=report[right+"_vs_"+left]
    return dict(pp=-values["pp"],wins=values["losses"],losses=values["wins"],
                cluster_ci95=[-v for v in reversed(values["cluster_ci95"])])


def render(result,sets,typing,metadata,comparison=None,segments=None):
    primary=result["primary"]
    labels=[k for k in ORDER if k in metadata]
    general=sets["general"]
    chosen=general["models"][primary]
    ms=general["models"]["ms"]
    diff=chosen["delta"]
    decision="通过" if result["passed"] else "未通过"
    out=['<!doctype html><html lang="zh-CN"><meta charset="utf-8">',
         '<meta name="viewport" content="width=device-width,initial-scale=1">',
         '<title>轻拼 · 本机模型评测</title><style>'+STYLE+'</style><main>',
         '<header><small>轻拼　/　Apple Silicon　/　离线候选排序</small>',
         '<h1>8M 与 16M 的准确率、延迟和内存</h1>',
         f'<p>预先选定的主模型 <b>{LABELS[primary]}</b> {decision}通用集的准确率和延迟标准。'
         f'对照为水杉 8M。测试使用同一台 Mac、同一份词库和同一批候选。</p></header>']
    out.append('<div class="grid">')
    for label,value,detail in [
        ("通用首选命中率",f'{chosen["top1"]*100/general["rows"]:.2f}%',f'水杉 {ms["top1"]*100/general["rows"]:.2f}%'),
        ("净增命中",f'{chosen["top1"]-ms["top1"]:+,} 条',f'新增 {diff["wins"]:,}，失去 {diff["losses"]:,}'),
        ("打分耗时 P95",f'{chosen["p95"]:.2f} ms',f'水杉 {ms["p95"]:.2f} ms'),
        ("进程内存增量",f'{metadata[primary]["memory"]:.2f} MiB',f'水杉 {metadata["ms"]["memory"]:.2f} MiB')]:
        out.append(f'<div class="card"><small>{label}</small><b>{value}</b><small>{detail}</small></div>')
    out.append('</div>')
    if comparison:
        out.append('<h2>16M 量化后值得换吗</h2>')
        entries=[]
        for a,b in (("four","eight"),("sixteen","eight"),("four","sixteen"),("tiny","eight")):
            if a not in metadata or b not in metadata: continue
            r=pair(comparison,a,b)
            delta=general["models"][a]["p95"]-general["models"][b]["p95"]
            mem=metadata[a]["memory"]-metadata[b]["memory"]
            entries.append((a,[LABELS[b],f'{r["pp"]:+.2f}',interval(r["cluster_ci95"]),
                               f'{r["wins"]-r["losses"]:+,}',f'{delta:+.2f}',f'{mem:+.2f}']))
        out.append(table(["方案","相较于","首选差值 pp","95% 区间","净增命中","P95 差值 ms","内存差值 MiB"],
                         entries,primary))
        out.append('<p class="note">只比较通用集。差值为左侧方案减去参照方案，pp 表示百分点。'
                   '区间按拼音聚类，跨过零表示这批数据尚不能确定哪个方案更准。'
                   '各方案可独立校准或微调，比较的是最终可部署模型。不同方案之间的多次对比只作参考。</p>')
        for tag in labels:
            if metadata[tag].get("stage")=="pretrain":
                out.append(f'<p class="note"><b>{LABELS[tag]}</b> 使用只做过语言预训练的权重。'
                           '该规格的排序微调版未通过应用回归，表中差异包含训练阶段的影响。</p>')
    out.append('<h2>切换数据集</h2>')
    for k,title in PANELS.items():
        checked=" checked" if k=="general" else ""
        out.append(f'<input name="set" type="radio" id="{k}"{checked}><label for="{k}">{title}</label>')
    for name,title in PANELS.items():
        sub=sets[name]
        total=sub["rows"]
        models=sub["models"]
        out.append(f'<section class="tab {name}"><p><b>{title}</b>　{total:,} 题，'
                   f'{sub["recalled"]:,} 题的正确答案在候选中。候选缺失也计入总题数。</p>')
        entries=[]
        for k in labels:
            v=models[k]
            entries.append((k,[bar(100*v["top1"]/total),f'{v["top1"]:,}',f'{v["delta"]["pp"]:+.2f}' if k!="ms" else "—",
                               f'{v["promoted_second"]:,}',f'{v["lost_first"]:,}',f'{v["p50"]:.2f}',
                               f'{v["p95"]:.2f}',v["over6"]]))
        out.append(table(["模型","首选命中","命中数","较水杉 pp","提升第二项","误降首项","P50 ms","P95 ms",">6 ms"],
                         entries,primary))
        d=models[primary]["delta"]
        out.append(f'<p class="note">主模型较水杉 {d["pp"]:+.2f} 个百分点。逐题配对 95% 区间为 {interval(d["ci95"])}，'
                   f'按拼音聚类的区间为 {interval(d["cluster_ci95"])}。仅为有至少两个候选的 {sub["timed"]:,} 题计时。</p>')
        out.append(f'<p class="note">提升第二项指从原词库的 {sub["second"]:,} 个正确第二候选中提到首位的个数。'
                   '误降首项指把词库原本正确的第一候选移走的个数。这两列都以词库原始顺序为准。</p></section>')
    if segments:
        out.append('<details open><summary>通用集在哪些输入上有改善</summary>')
        out.append('<p>比较主模型与水杉。覆盖率表示正确词在固定候选池中的比例，'
                   '它也是只改排序时的命中率上限。长度按目标汉字数计算，各分组可以重叠。</p>')
        labels_by_group={"all":"全部","chat":"聊天","web":"网页","short":"一至二字",
                         "long":"五字以上","no_context":"没有上文"}
        out.append('<div class="scroll"><table><thead><tr><th>分组</th><th>题数</th><th>候选覆盖率</th>'
                   '<th>水杉首选</th><th>主模型首选</th><th>主模型前三</th><th>首选净增</th></tr></thead><tbody>')
        for name,label in labels_by_group.items():
            if name not in segments: continue
            section=segments[name]
            count=section["rows"]
            our=section["models"][primary]
            baseline=section["models"]["ms"]["top1"]
            out.append(f'<tr><td>{label}</td><td>{count:,}</td><td>{section["recalled"]*100/count:.2f}%</td>'
                       f'<td>{baseline*100/count:.2f}%</td><td>{our["top1"]*100/count:.2f}%</td>'
                       f'<td>{our["top3"]*100/count:.2f}%</td><td>{our["top1"]-baseline:+,}</td></tr>')
        out.append('</tbody></table></div></details>')
    out.append('<h2>实际按键回放</h2>')
    t=typing["report"]
    v=t[primary]["all"]
    out.append(f'<p>每种模型回放相同的 {v["total"]:,} 次输入，共 {v["characters"]:,} 个按键。每次连续输入全部字母，'
               '保留实际查词、纠错、后台排队和 6 毫秒超时回退。计时不含宿主应用和窗口绘制。</p>')
    entries=[]
    for k in labels:
        if k not in t: continue
        r=t[k]["all"]
        entries.append((k,[bar(100*r["top1"]/r["total"]),f'{t[k]["word"]["top1"]:,}',f'{t[k]["full"]["top1"]:,}',
                           f'{r["page"]:,}',f'{r["p50"]:.2f}',f'{r["p95"]:.2f}',f'{r["last_p95"]:.2f}',
                           r["expired"],r["busy"]]))
    out.append(table(["模型","首选命中","有上文词","整句","首页可选","P50 ms","P95 ms","末键 P95","超时","繁忙"],entries,primary))
    typed=v["delta"]
    out.append(f'<p class="note">主模型与水杉在逐键输入后，首选相差 {typed["pp"]:+.2f} 个百分点，'
               f'按输入拼音聚类的 95% 区间为 {interval(typed["cluster_ci95"])} 个百分点。'
               '这些文档选自通用集，不能算作独立复现。</p>')
    out.append('<p class="note">有上文的词和无上文的整句各占一半。超时统计后台排序超出等待期限的次数，繁忙表示前一次排序仍在运行。'
               '候选打分表只比较候选选择，逐键表还包含拼音切分和引擎的决策，因此两表的命中率不能直接换算。</p>')
    out.append('<h2>本机资源</h2>')
    entries=[]
    for k in labels:
        r=metadata[k]
        start="—" if k not in typing["cold"] else f'{statistics.median(s["startup_ms"] for s in typing["cold"][k]):.1f}'
        entries.append((k,[r["parameters"],f'{r["weight"]/1e6:.2f}',f'{r["memory"]:.2f}',start]))
    out.append(table(["模型","独立模型参数量","权重 MB","内存增量 MiB","加载中位数 ms"],entries,primary))
    out.append('<p class="note">权重大小按十进制 MB 计算，不含词表、词库或运行库。内存为独立进程预热前后物理占用之差，'
               '三次测量取中位数。加载时间包含本地初始化，受磁盘缓存影响。</p>')
    out.append('<details open><summary>实验边界</summary><p>独立模型从随机权重训练，使用 20 字上文。'
               'INT4 和 INT8 指主要权重的存储精度。矩阵运算使用 FP16，运行时无需联网、水杉、教师模型或 ONNX Runtime。'
               '对照组使用原有水杉模型及其运行库。</p><p>首先比较三组开发数据，再冻结权重与评测程序。'
               '通用集是主要检验，聊天与网页各半。逐题和按拼音聚类的 95% 区间下界都需大于零，'
               '打分 P95 需同时不超过水杉的 1.10 倍及 6 毫秒。其余结果为补充对比。</p>'
               '<p>未见完整拼音集偏向较长且少见的拼音。同音集预先要求备选词实际可召回，难度与通用集不同。'
               '公开语料上的离线测试无法代表每位用户。机器满载时可能触发回退。实验权重仅供本机研究。</p></details>')
    out.append('<details><summary>试验文件校验值</summary>')
    for k in labels:
        out.append(f'<p>{LABELS[k]}<br><code>{escape(metadata[k]["sha"])}</code></p>')
    out.append('<p>冻结清单<br><code>'+escape(result["freeze"])+'</code></p></details></main></html>')
    return ''.join(out)


def create(folder,models):
    frozen=read(folder/"frozen.json")
    if set(models)!=set(frozen["models"]) or not set(models).issubset(LABELS):
        raise ValueError("Unexpected report models")
    verdict(folder)
    v=read(folder/"verdict.json")
    if v.get("typing")!=verify(folder): raise ValueError("Unverified key sessions")
    lineage=read(ROOT/"selection.json")["lineage"]
    meta={}
    for tag,source in models.items():
        if describe(source)!=frozen["models"][tag]: raise ValueError("Different model")
        parts=[Path(p) for p in str(source).split("::")]
        directory=parts[0]
        if (directory/"lm.qpc").exists():
            data=read(directory/"model.json")
            if data!=lineage["exports"][tag]: raise ValueError("Export differs from validation")
            stage=lineage["checkpoints"][data["source"]]["stage"]
            p=f'{data["parameters"]:,}'
            graph=directory/"lm.qpc"
        else: p,graph,stage="—",directory/"lm_step.ort","reference"
        size=graph.stat().st_size
        if len(parts)>1: size+=(parts[1]/"small.onnx").stat().st_size
        meta[tag]=dict(parameters=p,weight=size,memory=v["memory_mib"][tag],sha=sha(graph),stage=stage)
    scores={k:read(folder/(k+".json"))["counts"]["all"] for k in FINAL}
    info=dict(**v["sets"]["general"]["decision"],freeze=v["freeze"])
    target=folder/"report.html"
    segments=read(folder/"general.json")["counts"]
    target.write_text(render(info,scores,read(folder/"typing.json"),meta,
                             v["sets"]["general"]["comparisons"],segments))
    print(target)


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("folder")
    p.add_argument("models",nargs="+")
    a=p.parse_args()
    create(ROOT/a.folder,dict(paths(s) for s in a.models))
