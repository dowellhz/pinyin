"""Render a local report after all frozen comparisons finish."""
import json
from pathlib import Path
import sys


def report(root):
    def read(name):
        return json.loads((root/name).read_text())
    cfg=read("selected.json")
    cal=read("calibration.json")
    rows=[json.loads(s) for s in (root/"validation.jsonl").read_text().splitlines()]
    stats=read("scaling.json")
    test=read("test-metrics.json")
    cpu=read("cpu.json")
    diag=read("names.json") if (root/"names.json").exists() else []
    lines=[]
    add=lines.append
    add("# 轻拼 16M 候选排序模型扩充语料实验\n")
    add("2026-12-25 · RTX 4090 · 私有实验 · 未改动已安装的输入法\n")
    add("## 新的自然文本测试集\n")
    add("使用 1 万条聊天和 1 万条网页片段。基础引擎为所有模型提供相同的候选列表，最多八个，未召回计错。测试原文档、规范化原句、目标拼音与训练和验证隔离。排除旧题后高频拼音减少，样本偏难，百分比只适合同表比较。没有使用个性化、纠错、简拼或真实用户的点击记录。\n")
    add("| 方法 | 全部首选 | 聊天首选 | 网页首选 |")
    add("|---|---:|---:|---:|")
    for name,title in [("engine","词库原排序"),("ms","现有水杉 8M"),("previous","上一轮 16M，100 万条训练两遍"),
                       ("control-2","本轮 100 万条重复两遍"),("main-2","200 万条不同样本"),
                       ("control-5","本轮 100 万条重复五遍"),("main-5","500 万条不同样本"),
                       ("main-10","1000 万条不同样本"),("blend","现有 8M 与验证集选出的 16M 联合打分")]:
        vals=[f'{stats[group]["top1"][name]["rate"]:.2f}%' for group in ("all","chat","web")]
        add("| "+" | ".join([title,*vals])+" |")
    allstats=test["all"]
    n=allstats["total"]
    add(f'\n正确答案进入候选的题有 {allstats["recalled"]:,} 条，占 {100*allstats["recalled"]/n:.2f}%。其余 {n-allstats["recalled"]:,} 条仅靠候选重排无法解决。\n')
    add("## 同步数对照与差异\n")
    for k,t in [("main-2_control-2","200 万次曝光时增加样本与重复训练相比"),
                ("main-5_control-5","500 万次曝光时增加样本与重复训练相比"),
                ("main-10_main-5","1000 万条与 500 万条相比"),
                ("main-10_ms","1000 万条与现有 8M 相比"),
                ("blend_ms","联合打分与现有 8M 相比")]:
        d=stats["all"]["deltas"][k]
        a,b=d["ci95"]
        add(f'- {t}，首选相差 {d["points"]:+.2f} 个百分点，近似 95% 区间 [{a:+.2f}, {b:+.2f}]，多答对 {d["wins"]} 条，另有 {d["losses"]} 条从对变错。')
    add("\n区间按每题命中差的正态近似估算，只反映此测试集的抽样波动。单个随机种子，未估计重复训练与同拼音聚类带来的波动。1000 万与 500 万的比较同时增加了训练步数与样本量。\n")
    add(f'原排第二且正确的题共 {allstats["second"]} 条。现有模型将其中 {allstats["ms"]["recovered_second"]} 条提至首位，本轮所选模型提至首位 {allstats["qp"]["recovered_second"]} 条，联合打分提至首位 {allstats["blend"]["recovered_second"]} 条。\n')
    add(f'原本排在首位且正确的题共 {allstats["engine"]["top1"]} 条。现有模型把其中 {allstats["ms"]["lost_first"]} 条排到后面，本轮所选模型为 {allstats["qp"]["lost_first"]} 条，联合打分为 {allstats["blend"]["lost_first"]} 条。\n')
    add("## 训练与选型\n")
    add("训练 15,931,072 参数的双向 Transformer。首轮共享同一权重及 AdamW 状态，批量 200，BF16 混合精度，每 100 万次样本曝光更新 5000 次。词库顺序的权重只在 68,317 条固定验证集上选择。\n")
    add("| 训练进度 | 不同样本 | 参数更新 | 纯模型首选 | 加词库顺序后 |")
    add("|---|---:|---:|---:|---:|")
    for v in rows:
        title="对照" if v["stage"]=="control" else "新增"
        add(f'| {title} {v["seen"]//10000} 万 | {v["unique"]//10000} 万 | {v["updates"]} | {100*v["model"]/v["total"]:.2f}% | {100*v["combined"]/v["total"]:.2f}% |')
    add(f'\n新增组只在 200、500 和 1000 万条中选择。按验证结果选定 {cfg["checkpoint"]}，原始排序惩罚系数 {cfg["weight"]}，联合打分中实验模型的系数 {cal["alpha"]}。测试前已冻结。每个候选池都保留原始顺序用于计算位置惩罚。\n')
    add("按上文与目标拼接后的原句去重，共 1000 万条。聊天 400 万，通用网页 300 万，同音对照 150 万，专业领域 100 万，姓名地名 50 万。专业领域含 11.75 万合成提示，其他通过领域关键词筛取，含金融和医疗等。姓名地名用合成语境。聊天补入上一轮未重复的训练句及短句。去重无法排除近义改写。原文来源及许可见 Training/CORPUS.md。\n")
    if diag:
        add("## 指定姓名专项\n")
        add("每个姓名训练 30 条，按提供顺序编号。未召回的姓名在训练时显式加入候选。扩展词库排名来自独立引擎。INT8 专项使用六种未训练的提示，把已知姓名手动放在候选末尾，按纯模型得分排序。此项检查指定姓名能否排前，不纳入通用测试。\n")
        add("| 编号 | 原始全拼排名 | 扩展全拼排名 | 扩展简拼排名 | INT8 首选 |")
        add("|---|---:|---:|---:|---:|")
        for item in diag:
            add(f'| {item["index"]} | {item["original"] or "未召回"} | {item["extension_full"]} | {item["extension_short"]} | {item["first"]}/6 |')
    add("\n## Mac 独立推理\n")
    add(f'INT8 ONNX 为 {cpu["bytes"]/2**20:.2f} MiB。验证集前 {cpu["n"]} 组多候选输入中，量化与浮点首选一致 {cpu["fp_top1_agreement"]} 组。双线程 CPU 推理中位数 {cpu["p50_ms"]:.2f} 毫秒，P95 为 {cpu["p95_ms"]:.2f} 毫秒。上表通用评测使用训练机原权重，未测量化后的完整测试集。推理计时不含输入法其余开销。当前应用等待预算为 6 毫秒。ONNX 的 ids 接口与现有客户端图不兼容，不能直接替换。模型包含指定姓名的训练信息，仅限私有实验。')
    (root/"report.md").write_text("\n".join(lines)+"\n")


if __name__=="__main__": report(Path(sys.argv[1]))
