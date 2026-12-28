# 字在拼音纠错、简写与读音索引

自 0.9.3 起，运行时已简化为**单模型结构**：由确定性音节/键盘单次编辑候选、词库最短路初筛与内置中文 8M 语言模型（`1.2+` 为 `7,914,240` 参数的 `ModernLM-8M` / `QPCAUS06`，配合 [variant_mlp8.py](../solo/variant_mlp8.py) 训练的轻量无词表物理键距残差重排）统一比较；简拼与混拼使用确定性音节动态规划加 8M 受约束束搜索，不再打包或运行独立的 6.7 万参数卷积神经网络。本目录保留纯读音索引导出工具（`native_export.py`）以及 0.9.2 时代双模型对照实验归档代码。输入法在本机离线推理，无需 Python、训练数据或网络连接。

## 导出纯读音索引

在仓库根目录运行，使用 Python 3.12 与 pypinyin 0.55.0（无需 PyTorch 或第二模型权重）。导出目录必须尚不存在。

```bash
export PYTHONPATH="$PWD/Training/variants:$PWD/Training:$PWD"
python Training/variants/native_export.py --native Resources/Smart --out build/reproduce-reading
cmp Resources/Smart/variants.qpv build/reproduce-reading/variants.qpv
cmp Resources/Smart/model.json build/reproduce-reading/model.json
```

导出文件 `variants.qpv`（`QPRDG001`，0 个模型参数）仅包含合法拼音音节表、按音节编号的汉字读音索引以及关联的 8M 模型与词表摘要，共 120,657 字节。构建检查见 [Tools/smart.py](../../Tools/smart.py)，运行流程见[设计说明](../../docs/DESIGN.md#拼音纠错和简写展开)。发布版的[准确率对照](../../README.md#离线准确率对比)用原生引擎回放。

## 数据来源

| 来源 | 能回答的问题 | 本次用途 |
|---|---|---|
| [KNPTC 表 2](https://arxiv.org/pdf/1805.00741#page=5) | 2018 年论文分析的一批搜狗输入中，完整输入、局部简写、整串简写和其他错拼分别占 41.58%、34.74%、17.98%、5.70%。简写本身也可能有错 | 参考历史分布。未获原始日志，不能据此估计今天的 Mac 用户输入比例 |
| [微软研究院拼音回删研究](https://aclanthology.org/P11-2085.pdf#page=3) | 区分漏键、多键、替换、颠倒，分析平翘舌与鼻音混淆 | 定义变体种类 |
| [水杉 sentences-ctx-v1](https://github.com/metasequoiaime/chinese-ime-lm/tree/b51c40196a962b1242addc0744b23ff945e75e93/eval/sentences-ctx-v1) | 有明确上文、词和输入形式，可做词级对照 | 只评测。只读 `input`、`gold` 等字段，不用第三方候选训练 |
| [Zou 等，LREC 2026](https://lrec.elra.info/lrec2026-main-337) 和[中文纠错数据](https://github.com/junli-cuny/llm-ime-benchmark/tree/main/data/chinese_error_dataset) | 已有汉字、正确拼音和程序生成的错误拼音 | 只评测。原表来自 CSCD-IME。保留能核对的单次编辑，跳过其他模型预测 |
| [雾凇拼音](https://github.com/iDvel/rime-ice/blob/main/rime_ice.schema.yaml) 和[错音表](https://github.com/iDvel/rime-ice/blob/main/lua/corrector.lua) | 常见易混音和个别词语的误读 | 仅核对覆盖面，未导入表或规则代码。215 条错音提示中，仅 8 条直接符合本实验的六组单音节变化 |
| [LCCC-base 项目](https://github.com/thu-coai/CDial-GPT) 和[训练文件](https://huggingface.co/datasets/silver/lccc/tree/5bd582fa28cd7143f2f9c852e08e23089d677c44) | 日常对话中的真实中文片段 | 合成训练输入的中文来源。许可与取样说明见[语料文档](../CORPUS.md) |

另可参考 [PinyinGPT](https://aclanthology.org/2022.acl-long.133.pdf) 的多领域简拼测试与[基线仓库](https://github.com/VisualJoyce/Transformers4IME)，以及 [READIN 附录](https://arxiv.org/pdf/2302.07324#page=12) 对输入错误和选词错误的区分。[Aalto 实体键盘记录](https://userinterfaces.aalto.fi/136Mkeystrokes/) 可帮助分析英文按键习惯，有研究使用限制。以上三项没有加入本次训练。

## 合成样本

用 [pypinyin 0.55.0](https://github.com/mozillazg/python-pinyin) 对中文片段自动标音。只取 LCCC-base 训练文件前 640 万段对话内的合格片段，每段对话最多一条。排除联系方式、部分广告、过度重复等模式。每类 30,000 条，其中 12,000 条为 3–4 字，18,000 条为 5–8 字。

| 类别 | 操作 | 条数 |
|---|---|---:|
| 简拼 | 各音节第一个字母，或保留 zh、ch、sh | 22,500 和 7,500 |
| 混拼 | 前段全拼、后段全拼、交替、其余部分全拼 | 各 7,500 |
| 键盘错拼 | 漏键、重复、相邻颠倒、同排邻键、跨排邻键、插入邻键 | 各 5,000 |
| 易混音 | z/zh、c/ch、s/sh、an/ang、en/eng、in/ing | 每组 5,000，正反各 2,500 |

`unit` 是原对话编号，`target` 是中文，`syllables` 是分音节全拼，`clean` 是连续全拼，`keys` 是合成输入。`category` 和 `edit` 记录类别和操作。混拼另有 `mask`，键盘错拼和易混音各自带字母或音节位置，从零计数。每个变体配有原样全拼供训练和验证。缩写的多个目标可能共享键串，故 12 万个目标不等于 12 万种不同输入。统计时每个目标分别计分。

- 现有本机实验按 59 个不同文件的内容校验和标识排除集。过滤评测目标、上文与目标的连接串、拼音键串和可辨认的对话编号。同时排除保留项。变体和正确全拼都接受相同的拼音检查。
- 键盘错拼若也能逐音节解释为正常缩写，或同一输入可由六组易混音生成，就重新采样。混拼各类按保留全拼位置互斥。只替换一次合法的音节或编辑一次按键。
- 本轮严格隔离针对本次增量训练。基础 8M 模型以前已用过大量 LCCC 文本。不能据此宣称所有测试句从未出现在预训练里，也未排除近义改写。自动标音仍可能有多音字错误。合成配额不能代表真实使用概率。
- 训练包只含本批原始样本、校验和及授权信息。语料来自公开对话，仍可能含有不适宜文本，原文不放进安装包或源代码仓库。

## 独立题库

`prepare_external.py` 对两个源文件做校验。Zou 等的 CSV 只校验生成题目所需的七列。其 1,050 条有标签的记录中，816 条标为 `valid`，234 条标为 `invalid`。后者有 15 条记录零次编辑，另有 1 条缺编辑明细。其余 218 条中可解析 524 个错误标注，分别为 177 个替换、175 个漏键、172 个多键。论文列有颠倒这一类，CSV 明细未单列。

| 输出 | 数量与口径 |
|---|---|
| `Abbreviations.tsv` | 水杉 6,317 个池中有 1,631 句和 4,686 个词。词级简拼 1,043，混拼 1,287，全拼 2,356。只导出前两类，忽略上下文，从头生成候选 |
| `Keyboard.tsv` | 取可核验的 102 个键盘错拼片段和 102 个原样对照。每条原句最多一个片段，优先连续长片段，95 个有 5–8 字。每组替换 37、漏键 27、多键 38。样本小且偏长 |
| `Phonetic.tsv` | 从水杉全拼词中去重、核对拼音、生成一次合法混音。1,445 组混音与全拼对照。混音由本项目合成 |

这些题与原始论文的计分任务不同，不直接引用作者成绩。三份 TSV 使用 `group`、`keys`、`target` 三列，可作为独立评测输入。不要混合配对全拼和变体来报告一个总百分比。部分水杉词已用于历史评估。第三方材料只用于本机核对，重新分发前需独立检查上游授权。

## 生成与训练

从仓库根目录运行。使用 Python 3.12、pypinyin 0.55.0 及训练环境中的 NumPy、Torch、safetensors。CUDA 环境见 [Linux 依赖](../linux-cu130.lock)。使用自己的新输出目录。`--exclude` 需要提供所有相关开发和测试集，代码示例中的环境变量均指向数据持有者提供的本地文件。只提供部分评测文件会改变排除结果和最终指纹。

```bash
export PYTHONPATH="$PWD/Training:$PWD"
python -m unittest discover -s Training/variants
python Training/variants/prepare_external.py --pool "$POOL" --keyboard "$KEYBOARD_CSV" \
  --out build/variant-evaluation
exclude=("$HELD"/*.jsonl "$HELD"/*.tsv "$POOL" build/variant-evaluation/*.tsv)
python Training/variants/build_variants.py --chat "$CHAT" --exclude "${exclude[@]}" \
  --out build/variant-training
python Training/variants/split.py --chat "$CHAT" --input build/variant-training \
  --exclude "${exclude[@]}" --out build/variant-splits
python Training/variants/pack_choices.py --input build/variant-training --out build/spellings.txt
clang -Os -fobjc-arc -Wall -Wextra -Werror -ISources -framework Cocoa Sources/{Engine,English}.m \
  Training/variants/pool.m -o build/variant-pool
build/variant-pool "$PUBLIC_WORDS" <build/spellings.txt >build/choices.tsv
python Training/variants/pack_choices.py --input build/variant-training --pool build/choices.tsv \
  --exclude "${exclude[@]}" build/variant-splits/{dev,hold}.jsonl --out build/choices.npz
```

先执行 `./build.sh`，将 `PUBLIC_WORDS` 指向该次构建的 `build/QingPin.app/Contents/Resources/words.bin`。生成训练样本和切分时使用相同的排除集。切分先移除训练对话、目标词和拼写，再生成独立的 `dev.jsonl` 和 `hold.jsonl`，另存为带原样全拼对照的 TSV。仅训练按键模型可跳过候选打包和中文模型续训。

将 `variants.jsonl.gz`、`manifest.json`、`LCCC-LICENSE`、`choices.npz`、`Resources/Smart/vocab.json` 和 `Training/weights/qingpin-8m.safetensors` 放入训练机独立目录，保留原文件名。只需同步训练代码及 `solo` 辅助模块。排除集、题库、个人数据、第三方输入法文件和预测结果均不作为训练机输入。以下指令在已配置训练环境、GPU 空闲时执行。

```bash
python Training/variants/train_channel.py --input "$TRAIN" --train --out channel1
python Training/variants/train_rank.py --input "$TRAIN" --train --out rank1
python -m solo.native rank1/rank-2.safetensors native-2 --root Resources/Smart
```

前两步可独立训练，最后在本机评估它们的组合。

1. `channel.py` 使用 6 层一维卷积，宽度 48，预测输入形式、单次拼音修复动作、简写位置应展开的音节。共 66,752 参数。每轮 120,000 个变体和 120,000 个原样对照，16 轮。FP16 存档为 139,992 字节。
2. `train_rank.py` 从 0.9.1 相同的 7,905,280 参数模型开始，3 轮。全量训练目标参与语言建模。其中 119,059 条有至少一个同长度的公开词库竞争项，可算排序损失。附带原模型分数约束和分布蒸馏，保留原有解码阈值所需的标度。候选列表中的正确答案只在监督训练时加入。推理时只向引擎发送拼音。
3. `propose.py` 与 `decode.py` 提出最多三条修复和三条简写展开。纠错后的词必须能完整读出该全拼。`beam.py` 对高概率缩写按拼音约束搜索字符，最多两个音节切分、每步 12 条路径。`combine.py` 在现有候选和新路径间做保守选择。两部分共 7,972,032 个参数。这些实验不会改变运行中的输入法。

## 评估续训实验

`evaluate.py` 用相同词库对比原有排序、续训后的 8M、拼写修正、简写搜索和短词保护。把训练输出的 `rank1`、`native-2`、`channel1` 放进同一目录 `MODELS`。将 `BASE_APP` 设为未加载纠错模型的基准应用路径。探针使用 `./build.sh` 生成的 `build/SmartRanker.o`。报告使用开发集调参，固定配置后再用 `hold.tsv` 复核。此处的结果只适用于实验组合。

```bash
mkdir -p build/variant-bench/Contents/Helpers
clang -ISources -O2 -fobjc-arc -Wall -Wextra -Werror -framework Foundation \
  -framework Accelerate -lc++ Sources/{Engine,English,Learning}.m -lsqlite3 \
  build/SmartRanker.o MobileBench/probe.m -o build/variant-bench/Contents/Helpers/QingPinProbe
python Training/variants/evaluate.py build/variant-splits/dev.tsv --app "$BASE_APP" \
  --bench build/variant-bench --model "$MODELS" --pool build/variant-pool \
  --out build/variant-dev.json
```
