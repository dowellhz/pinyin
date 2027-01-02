# 字在模型训练与研究目录导览

本目录包含字在离线中文语言模型、二元搭配表、短词索引与读音索引的构建代码、复现实验及技术文档。**日常编译与使用输入法无需运行本目录中的脚本**（应用所需的量化权重与索引已随 [Resources/](../Resources) 打包）。

---

## 先选要复现的结果

| 目标 | 从哪里开始 | 可以核对什么 |
|---|---|---|
| 用 CPU 运行一次模型 | [从已有模型开始](MODEL.md#从已有模型开始) | 两组 `bianyi` 同音词评分，FP32 重新导出与应用内 INT8 文件逐字节一致 |
| 看模型在输入法里是否有用 | [公开题库实测](MODEL.md#公开题库实测) | 在 Mac 回放 800 道开发题和 200 道留出题，检查新增命中和退步 |
| 自己训练小样例 | [三阶段教学实验](MODEL.md#可以直接跑的三阶段教学实验) | 用仓库内的示例跑通流程。完整生产语料、教师模型和中间检查点未公开 |
| 分析为什么增加训练量仍未胜出 | [训练曲线](PROGRESSIVE_8M.md) → [控制训练量的对照](RECIPE_8M.md) | 在同一验证集上看交叉熵，再核对候选命中率。两轮实验都没有替换随包模型 |

**先确认版本。** 应用内使用 `QPCAUS10`（8 层、32 字窗口）。[早期尺寸对照](solo/README.md)记录 6 层模型和 20 字窗口。历史实验中的版本号只标识当次构建。阅读顺序见[项目文档目录](../docs/README.md)。

## 一、核心文档导览

| 文档 | 内容说明 |
|---|---|
| **[ZIZAI_1_TRAINING.md](ZIZAI_1_TRAINING.md)** | **`Zizai-1` 模型训练全记录**：8M Full-INT8 结构与自归一化打分原理、104.6 亿零重复语料配比、百亿 WSD 预训练 + 35M/48M 异构双教师蒸馏五步流程、演化图表、40,715 题盲测数据及[负协同治理与下一代储备](ZIZAI_1_TRAINING.md#五负协同任务冲突与翘翘板效应治理与下一代演进储备) |
| [RECIPE_8M.md](RECIPE_8M.md) | **五组等量重训** · 每组 2.4 亿个目标，对话占比、余弦退火、标点边界、跨句拼接与权重平均的影响 |
| [PROGRESSIVE_8M.md](PROGRESSIVE_8M.md) | **8M 从零训练实测** · [验证损失曲线](figures/progressive-8m.svg)、17 次测量、双端八类命中率和逐键延迟 |
| [NEXT_8M.md](NEXT_8M.md) | **新一轮 8M 设计** · 四键简拼漏召回定位、轻量初筛、从零训练的数据边界和停止条件 |
| [MODEL.md](MODEL.md) | **模型实操指南** · [训练曲线与发布权重](MODEL.md#从训练日志追到发布权重)、[数据集清单](CORPUS.md#八层模型的训练数据)、三组 CPU 续训对照、从零训练、INT8 导出、[1,000 题复测](MODEL.md#公开题库实测)与[八类误差分析](MODEL.md#八类诊断与误差分析) |
| [MODEL_HISTORY.md](MODEL_HISTORY.md) | **十二代演进通俗全记录**：从初代实验、`1.2–1.3` `ModernLM-8M` 到当前 `ModernLMv2-8M`（`QPCAUS10`）的痛点、取舍与搜狗/百度完整对比 |
| [TRAINING_LESSONS.md](TRAINING_LESSONS.md) | **`ModernLMv2-8M`（`QPCAUS10`）训练与协同教训**：INT4 vs INT8 取舍、16M 跨尺度蒸馏、`<bos>` 后半句根因训练、双模态防误纠与神经词格经验总结 |
| [MODERN_8M.md](MODERN_8M.md) | **新一代 8M 架构与缩放律**：`QPCAUS06` / `QPCAUS10` 网络结构、四阶段训练方法，以及 12 组 `(d, H, H_kv, L) × Token` 缩放律定量实验 |
| [solo/SHORT_WORDS.md](solo/SHORT_WORDS.md) | **短词索引（`short.qps`）**：157,425 条二至四字词读音的全拼、简拼、混拼离线词频编译与独立复测 |
| [variants/README.md](variants/README.md) | **拼音纠错与读音索引（`variants.qpv`）**：`QPRDG001` 零参数读音索引导出、合成错拼/简混拼评测与残差重排实验 |
| [CORPUS.md](CORPUS.md) | 上游公开语料来源、过滤去重规则、留出集防泄漏协议与开源许可边界 |

---

## 二、目录结构与代码分层

| 子目录 | 角色 | 核心文件 |
|---|---|---|
| [weights/](weights) | **仓库中的 FP32 训练权重** | `qingpin-8m.safetensors`（可继续训练的 83 个 FP32 张量，`7,914,574` 参数）、`training.json` |
| [examples/](examples) | **CPU 快速示例** | `sentences.txt`、`ranking.jsonl`、`name8.tsv`（无需大规模语料即可跑通本地训练与校验） |
| [solo/](solo) | **8M 单模型主力与索引工具** | **当前 `Zizai-1`（`QPCAUS10`）生产主线**：[modern_model.py](solo/modern_model.py)、[variant_mlp8.py](solo/variant_mlp8.py)、[native.py](solo/native.py)、[native_tests.mm](solo/native_tests.mm)、[short_words.py](solo/short_words.py)（`short.qps`）、[transitions.py](solo/transitions.py)（`pairs.qpl`）、[name8.py](solo/name8.py)、[verify_app.sh](solo/verify_app.sh)<br>**早期 6 层 / `QPCAUS06` 阶段对照脚本**：[pretrain_modern8.py](solo/pretrain_modern8.py)、[fit_modern8.py](solo/fit_modern8.py)、[preference_qat8.py](solo/preference_qat8.py)、[scaling_dhl8.py](solo/scaling_dhl8.py)、[train8.py](solo/train8.py)、[mark8.py](solo/mark8.py) 及 [solo/README.md](solo/README.md) 中归档的初代实验 |
| [variants/](variants) | **读音索引与变体评测** | [native_export.py](variants/native_export.py)（导出 `variants.qpv`）及合成错拼/简混拼评测工具 |
| [ambiguity/](ambiguity) | **同音歧义工具** | 同音双字词留出集与最小对立组筛选辅助模块 |
| [legacy/](legacy) | **0.8 时代早期实验归档** | 早期 7 层 16M 双向辅助排序器、Tatoeba / 千万组语料对照脚本与 [DATA.md](legacy/DATA.md) |

---

## 三、早期历史实验归档（`Training/legacy/`）

<details>
<summary>展开查看 0.8 时代早期 16M 双向模型与千万组语料对照复现步骤</summary>

下文保留早期双向模型（`15,931,072` 参数，7 层双向 Transformer）与千万组语料扩展对照实验说明，对应脚本均已归档至 [legacy/](legacy)。以下命令需自行准备 `build/qp-train/cmn.tsv.bz2`，建议在单独的虚拟环境中运行。

```sh
python3.12 -m venv build/qp-train/venv
py=build/qp-train/venv/bin/python
"$py" -m pip install pypinyin==0.55.0 opencc-python-reimplemented==0.1.7 torch==2.8.0 numpy==2.2.6
"$py" Training/legacy/prepare.py build/qp-train/cmn.tsv.bz2 build/qp-train/replay-v1
"$py" Training/legacy/train.py --data build/qp-train/replay-v1
```

百万组与千万组语料实验的来源与切分规则见 [CORPUS.md](CORPUS.md) 与 [legacy/DATA.md](legacy/DATA.md)，脚本位于 `Training/legacy/{corpus,audit_corpus,experiment,scale_data,scale_train,scale_score,compare}.py`，GPU 环境锁定文件见 [linux-cu130.lock](linux-cu130.lock)。所有生成数据均写入本地忽略提交的 `build/qp-train/`。

</details>
