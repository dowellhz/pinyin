"""Write a self-contained local deployment and evaluation note. No raw input texts."""
from pathlib import Path
import json
import re
import shutil
import sys

from paired_speed import RESULTS,ROOT,digest,HOLDOUT


def read(path):
    return json.loads(path.read_text())


def render():
    choice=read(RESULTS/"frozen.json")
    name=choice["name"]
    root=RESULTS/name
    data=read(root/"final.json")
    assert data["files"]==choice["files"] and data["benchmark"]==HOLDOUT
    log=(ROOT/"chosen-replay.log").read_text()
    if log.count("personalization OK")!=3: raise ValueError("Complete replay first")
    footprint=[float(n) for n in re.findall(r"footprint delta ([0-9.]+)",log)]
    replay=re.findall(r"Top 1 .+? ms",log)
    r=data["all"]
    d=r["delta"]
    a,b=d["ci95"]
    lines=[]
    add=lines.append
    add("# 轻拼轻量候选重排评测\n")
    add("实验仅在私有工作区运行。使用同一个水杉 8M 模型作为基准和组合的主体。组合额外并行运行一个轻拼小模型。16M 和 Qwen 只用于训练及诊断。没有安装、替换当前输入法或上传到公开仓库。\n")
    add(f'最终选择 **{name}**。辅助模型有 1,090,656 个参数，读取最近 8 个上文字，采用 16M 蒸馏权重。Qwen 继续微调的版本在验证集上表现稍差。在 {r["total"]:,} 条封存的新题上，多答对 {d["wins"]} 条，另有 {d["losses"]} 条从对变错。净变化 {d["points"]:+.3f} 个百分点，逐题配对的近似 95% 区间 [{a:+.3f}, {b:+.3f}] 个百分点。区间按命中差的标准误计算，未估算不同随机种子、近义重复或同拼音聚类的影响。\n')
    add("## 新题首选命中\n")
    add("| 来源 | 总数 | 正确答案进前八 | 水杉 8M | 轻拼组合 | 净变化 |")
    add("|---|---:|---:|---:|---:|---:|")
    for key,title in [("all","全部"),("chat","聊天"),("web","网页")]:
        v=data[key]
        n=v["total"]
        add(f'| {title} | {n:,} | {v["recalled"]:,} | {v["baseline"]/n:.2%} | {v["combined"]/n:.2%} | {v["delta"]["points"]:+.3f} 个百分点 |')
    add(f'\n原来第二项正确的题有 {r["second"]} 条。基准提到第一位 {r["second_first"][0]} 条，组合提到第一位 {r["second_first"][1]} 条。原来第一项就是正确答案时，基准将其中 {r["first_lost"][0]} 条排到后面，组合为 {r["first_lost"][1]} 条。\n')
    add("## 同机速度与内存\n")
    add(f'原生代码逐题交替执行顺序，提前预热 50 轮，计时包含拼接张量、模型运行、合并和取首选。{r["timed"]:,} 道有至少两项候选的题进入计时。零候选和单候选题只计入准确率。\n')
    add("| 指标 | 水杉 8M | 轻拼组合 |")
    add("|---|---:|---:|")
    for field in ("p50","p95","p99"):
        add(f'| {field.upper()} | {r[field][0]:.3f} ms | {r[field][1]:.3f} ms |')
    add(f'| 超过 6 毫秒的次数 | {r["over6"][0]} | {r["over6"][1]} |')
    add(f'| 独立回放进程物理内存增量 | {footprint[0]:.2f} MiB | {footprint[1]:.2f} MiB |')
    add(f'\n辅助 ONNX 文件占 {data["model_bytes"]/2**20:.2f} MiB。P95 相对变化 {100*(r["ratio"]-1):+.2f}%。验收要求 P95 不超过 6 毫秒且相对基准增加不超过 10%，首选率差的 95% 区间下限大于 0。速度{"通过" if data["meets_latency"] else "未通过"}，准确率{"通过" if data["meets_accuracy"] else "未通过"}。测试的是本机候选评分耗时，完整应用还要考虑键盘事件、词库召回、个性化、路由规则、忙碌和超时回退。\n')
    add("独立应用资源回放按基准、组合、损坏配置回退的顺序运行。以下结果只验证固定回归样例。\n")
    for item in replay: add("- "+item)
    add("\n## 模型选择与复现\n")
    add("仅用 68,317 条旧验证题选权重，再在同一套验证题中抽取聊天及网页各 4,000 条测试速度。符合速度限制的模型按完整验证集首选数选出，分数相同时选择文件小的版本。表中的数值属于验证阶段。\n")
    add("| 方案 | 验证首选命中 | 相对基准 P95 变化 |")
    add("|---|---:|---:|")
    add("| 水杉 8M | 37,718 | 基准 |")
    for path in sorted(RESULTS.glob("*/mixed-valid.json")):
        trial=read(path)
        add(f'| {trial["name"]} | {trial["valid"]:,} | {100*(trial["all"]["ratio"]-1):+.2f}% |')
    add("\nQwen 版在 6 万组两选一训练题上继续学习，其中聊天 3.6 万，网页 2.4 万。先分开编码上文和候选，再按候选在上文条件下的总对数概率比较等长汉字。验证诊断只看两个原模型意见不同、至少一个正确、候选等长且有上文的例子，不能外推到普通输入。\n")
    if (ROOT/"teacher-run.log").exists():
        text=(ROOT/"teacher-run.log").read_text()
        p=re.search(r"probes top1 (\d+) (\d+) first_correct (\d+)",text)
        if p:
            q,n,ms=map(int,p.groups())
            add(f"在这 {n:,} 道分歧题中，水杉 8M 选对 {ms:,}，轻拼 16M 选对 {n-ms:,}，Qwen3-8B-Base 选对 {q:,}。\n")
    add(f"封存文件 SHA-256 为 `{HOLDOUT}`。训练、验证、前一次测试已用的文档、完整规范化句子与目标拼音均已排除。评测只涵盖抽样得到的中文全拼候选，未使用私人姓名作为评测题。语料与流程见 Training/README.md。\n")
    add("教师及基准可查阅 [Qwen3-8B-Base](https://huggingface.co/Qwen/Qwen3-8B-Base) 和 [水杉 8M](https://huggingface.co/msime/pinyin-ime-keystroke-reranker-8M) 的模型说明。")
    (RESULTS/"compact-report.md").write_text("\n".join(lines)+"\n")
    bundle=RESULTS/"Compact"
    bundle.mkdir(exist_ok=True)
    for f,sha in choice["files"].items():
        assert digest(root/f)==sha
        shutil.copyfile(root/f,bundle/f)


if __name__=="__main__": render()
