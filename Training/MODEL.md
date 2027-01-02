# 字在 8M 中文候选排序模型

字在先把拼音切分并召回候选，再用这个模型给每个候选打分。例如，`bianyi` 在「病毒发生了」后应选「变异」，在「这段代码还没有」后应选「编译」。模型只看最近的中文上文与候选本身。应用还会用汉字搭配表补充候选，参考手动置顶、学习记录和词频。

**第一次读，建议先跑一个例子，再选一条路线。** 本文当前的应用基准是 Mac 独立版 1.1.0（构建 53，随包模型 **`Zizai-1`**，二进制格式仍为 `QPCAUS10`）。模型格式由文件头标识，应用版本号与模型代次分别记录；文中保留的历史实验曲线与早期 `1.0.5` 对照记录均已单独标明版本。模型相同也要单独验证应用的输入和上屏行为。

| 想学什么 | 从哪里开始 | 能自己验证什么 |
|---|---|---|
| 新模型 `Zizai-1` 怎么训出来 | [Zizai-1 训练全记录](ZIZAI_1_TRAINING.md) → [十组对比与训练曲线](ZIZAI_1_TRAINING.md#三训练全过程五阶段流水线每一步讲透) | 查看百亿零重复预训练、35M/48M 异构双教师蒸馏与锁定 INT8 校准全过程 |
| 同样训练量下，哪些设置有效 | [五组等量重训](RECIPE_8M.md) → [逐次验证](figures/recipe-8m.csv) | 区分学习率、数据配比与权重平均的收益，比较整句和目标字损失 |
| 增加训练数据后何时停 | [8.5 亿个目标的从零训练](PROGRESSIVE_8M.md) → [曲线原始数值](figures/progressive-8m.csv) | 检查连续四次损失的首尾差与极差，对照新旧模型的输入效果 |
| 同音词为什么会换顺序 | [加载权重](#从已有模型开始) → [三组续训实验](#三组续训实验) | 打分、最小分差、训练前后变化 |
| 如何选数据和防止泄漏 | [从语料到候选](#从语料到候选) → [语料筛选](CORPUS.md#筛选前后) | 分片数、抽样比例、固定候选的命中上限 |
| 怎样做一个小模型 | [从零训练与蒸馏](#从零训练与蒸馏) → [结构与打分](#结构与打分) | 在 CPU 上训练并导出教学模型，理解它与发布模型的差别 |
| 正式模型的训练记录在哪里 | [日志与发布权重](#从训练日志追到发布权重) → [复算发布版交叉熵](#用公开题测量发布权重的交叉熵) | 区分预训练损失、蒸馏指标和事后复测 |
| 怎样读 Loss 曲线 | [训练与验证损失](#训练与验证损失) → [架构对照](#怎样在体积和效果之间选择) | 比较 12 组架构的 84 个记录点，观察训练后期的收益 |
| 如何判断有没有进步 | [公开题库实测](#公开题库实测) → [八类诊断与误差分析](#八类诊断与误差分析) | 复跑 1,000 道公开题，逐题统计收益与退步 |
| 如何检查发布文件 | [手动量化与构建](#手动量化与构建) → [文件校验](#文件校验) | 从 FP32 重新生成相同的 INT8 模型文件 |

[Zizai-1 训练全记录](ZIZAI_1_TRAINING.md) · [通俗演进全记录](MODEL_HISTORY.md) · [训练与协同教训](TRAINING_LESSONS.md) · [新一代 8M 架构与缩放律](MODERN_8M.md) · [同规模横向评测](solo/COMPARISON_8M.md) · [模型定义](solo/modern_model.py) · [历史训练命令](solo/recipe8.py) · [训练数据署名](../Resources/Smart/NOTICE)

## 从已有模型开始

当前随包发布权重为字在新一代 8M 模型系列首版 **`Zizai-1`**（骨架为 `ModernLMv2-8M`，原生二进制格式 `QPCAUS10`：在 `104.6 亿` 零重复目标位置上完成多域从零预训练后，经 `35.4M` 深窄型与 `48.3M` 宽深型异构双教师四阶段跨尺度蒸馏与锁定 INT8 网格零漂移校准，导出前完成了[行为水印](#行为水印)与无上文姓名校准；完整架构原理与训练数据曲线见 **[ZIZAI_1_TRAINING.md](ZIZAI_1_TRAINING.md)**）。[核对训练日志与发布权重](#从训练日志追到发布权重)还可以对照早期几代模型保留了哪些归档数据。普通 Git 克隆即包含 FP32 与 INT8 两份权重，无需 Git LFS。默认构建使用 `Resources/Smart`、`Resources/pairs.qpl`、`Resources/name-scores.json` 和独立的[短词索引](solo/SHORT_WORDS.md)，无需 Python 训练环境、网络模型服务或第三方推理库。

| 文件 | 字节数 | 用途 |
|---|---:|---|
| [qingpin-8m.safetensors](weights/qingpin-8m.safetensors) | 31,665,840 | `Zizai-1` 的 83 个 FP32 参数张量（`7,914,574` 参数）及词表摘要，可继续训练 |
| [lm.qpc](../Resources/Smart/lm.qpc) | 8,080,736 | 应用内的 `QPCAUS10` Full-INT8 量化权重（macOS 与 iOS 共享） |
| [vocab.json](../Resources/Smart/vocab.json) | 135,197 | 12,288 个字符与整数 ID 的固定映射 |
| [model.json](../Resources/Smart/model.json) | 566 | 模型代号（`Zizai-1`）、格式、规格、上下文窗口（32 字）和对应的 SHA-256 摘要 |
| [variants.qpv](../Resources/Smart/variants.qpv) | 120,657 | `QPRDG001` 零参数合法音节与汉字读音索引（绑定当前模型与词表摘要） |
| [name-scores.json](../Resources/name-scores.json) | 1,182 | 同一份 INT8 模型计算的无上文姓名分数，供冷启动时使用 |
| [pairs.qpl](../Resources/pairs.qpl) | 992,940 | 288,992 对常见相邻汉字的量化代价，供全拼组词使用 |
| [short.qps](../Resources/short.qps) | 2,184,652 | 独立生成的 157,425 条二至四字词读音，包含全拼和混拼排序数据 |

在仓库根目录使用 Python 3.12。下面的测试只需要 CPU，使用临时目录，不会覆盖内置模型或安装输入法。

```sh
python3.12 -m venv build/train8-venv
py=build/train8-venv/bin/python
"$py" -m pip install -r Training/requirements-8m.txt
export PYTHONPATH=Training
"$py" -m solo.train8 verify
"$py" -m unittest -v solo.test_train8 solo.test_modern8
"$py" -m solo.train8 score --context 病毒发生了 编译 变异
"$py" -m solo.train8 score --context 这段代码还没有 变异 编译
```

`verify` 会核对[训练清单](weights/training.json)、分片计划摘要、FP32 文件与字表，重新量化后按摘要核对 `lm.qpc`、`vocab.json` 和 `LCCC-LICENSE`，对 `model.json` 忽略额外读音索引字段，对 `NOTICE` 检查共有前缀。完整应用资源另用下面的 `--check-bundle` 检查。`score` 打印每个候选的平均分，分数越高越靠前，前两例的第一名应分别是「变异」和「编译」。这是模型单独排序的结果。

### 用自己的句子或易混词续训

```sh
"$py" -m solo.train8 train \
  --corpus Training/examples/sentences.txt \
  --rank Training/examples/ranking.jsonl \
  --out build/demo8 --steps 3 --batch 4
"$py" -m solo.train8 score --weights build/demo8/model.safetensors \
  --context 清明前后正是采茶的 世界 时节
```

- [普通语料](examples/sentences.txt)用 UTF-8，每行一段中文。中文常用标点及相应半角标点用同一个分隔符表示。遇到词表外字符时切开，长段按最多 32 个预测位置分块。
- [易混词](examples/ranking.jsonl)用 UTF-8 JSONL，每行一组。`context` 是上文，`choices` 包含 2 到 8 个不重复的候选，每个包含 1 到 12 个表内汉字。`target` 必须在候选中。正确答案可以放在任意位置。
- 两种输入提供一种即可。一起提供时每步各取一批，对两个目标的损失求和。示例只验证数据、梯度、保存和加载流程，不能据此判断准确率提升。
- 默认从公开权重出发，用全新的 AdamW 优化器。使用 `--weights build/demo8/model.safetensors` 接着训练，或使用 `--random-init` 从随机参数训练早一代 `QPCAUS06`。可选 `--device cuda`、`--seed`、`--lr`。每次指定新的 `--out` 目录。
- 输出包含 `model.safetensors`、`Smart/` 和记录参数与摘要的 `run.json`。单独导出的 `Smart/` 不含绑定权重摘要的 `variants.qpv`，也不生成搭配表、短词索引和姓名分数。请使用独立构建，保留原有发布资源。应先保留一批与训练文档、拼音分离的文本，比较新旧效果再部署。小样本微调可能让其他场景退步。

```json
{"context":"过了小桥，前面有一座","choices":["公元","公园"],"target":"公园"}
```

### 手动量化与构建

```sh
"$py" -m solo.native Training/weights/qingpin-8m.safetensors build/reexport8 \
  --root Resources/Smart --bits 8
cmp Resources/Smart/lm.qpc build/reexport8/lm.qpc
```

在 Apple Silicon Mac 上，`./build.sh` 构建默认版本，`./build.sh --independent-model build/demo8/Smart` 在独立目录中构建实验应用。两者都不会安装。默认构建会按 [Tools/smart.py](../Tools/smart.py) 中固定的摘要核对资源。

可以使用下面的无界面测试验证导出的模型和实际应用。第一条命令直接检查模型。默认使用研究目录中的历史测试词库，首次克隆没有这份词库时，会根据公开词表生成索引，并打印本次索引的 SHA-256。最后一条命令使用刚构建的应用自带的权重、词库和编译对象。

```sh
bash Training/solo/check.sh build/reexport8
./build.sh
python3 Tools/smart.py --check-bundle build/QingPin.app
build/QingPin.app/Contents/MacOS/QingPin --check
bash Training/solo/verify_app.sh build/QingPin.app
```

### 全拼组词表

[构建脚本](solo/transitions.py)只读取 `base`、`extend8` 两阶段计划里的 75 个预训练分片，去重后共 1,471,156,931 个汉字。对话分片权重为 3，网页分片为 1。起止标记隔开不同句子。加权次数达到 500 的相邻汉字对使用条件概率和 20% 的单字概率平滑，按负对数乘 12 量化为一个字节。其他字符使用回退代价。表中没有整句、用户记录、测试答案或水印提示。

如保有原始训练分片，可在仓库根目录重新生成并逐字节核对。日常构建直接使用已打包的表。训练分片没有随仓库分发。

```sh
PYTHONPATH=Training "$py" -m unittest solo.test_transitions
PYTHONPATH=Training "$py" -m solo.transitions --root build/qp-train/solo --out build/check-pairs.qpl
```

默认应用增加少量候选前缀，并在同一次模型计算中比较不同的同音末字。独立导出的实验模型默认沿用原候选池。固定候选的模型评测不包含上述召回增益，评价输入体验请使用逐键测试。

## 从语料到候选

[Zizai-1 百亿语料工程](ZIZAI_1_TRAINING.md#二数据工程百亿零重复语料是怎么炼成的)说明当前 `1.1.0` 随包模型的 `104.6 亿` 零重复多域预训练语料与四阶段蒸馏候选集；[八层模型历史语料清单](CORPUS.md#八层模型的训练数据)则保留早期八层实验的分片与抽样记录。以下先用早期数据说明如何从原始文本构造候选组。

同样输入 `bianyi`，词库负责找出「编译」和「变异」，语言模型负责判断哪个更适合上文。前者叫**召回**，后者叫**排序**。如果词库与组词路径都没有生成「编译」，只对已有列表重新排序，结果里也不会出现「编译」。这是分开准备数据和评估两步的原因。

### 每种数据教会模型什么

| 数据 | 从哪里来 | 怎样使用 | 主要局限 |
|---|---|---|---|
| 对话 | [LCCC-base 和 LCCC-large](https://huggingface.co/datasets/silver/lccc)，[许可原文](../Resources/Smart/LCCC-LICENSE) | 从一条发言中提取中文片段，预测下一个字，学习口语搭配 | 多轮聊天的发言者和语境可能变化，不能任意拼接 |
| 网页 | [FineWeb-2 中文子集](https://huggingface.co/datasets/HuggingFaceFW/fineweb-2)，[数据库署名许可](https://opendatacommons.org/licenses/by/1-0/) | 过滤网页噪声，补充书面用法、长句与领域词 | 样本可能含模板、转载、错字和个人信息 |
| 候选组 | 原句片段、自动标音与[公开词库](../Data/NOTICE.md)，见[候选语料 v2](CORPUS.md) | 用原句中的字做目标，用同一键串下自然召回的其他写法做竞争项 | 自动标音可能选错多音字，同音替代也可能合理 |
| 教学样例 | [8 行文本](examples/sentences.txt)和 [8 组候选](examples/ranking.jsonl) | 在 CPU 上检查损失、梯度、保存、导出是否连通 | 训练中已经见过，不能拿来报告泛化效果 |
| 测试题 | [公开开发集](../MobileBench/suite/dev.tsv)和[公开留出集](../MobileBench/suite/holdout.tsv) | 固定键串、上文与目标，比较引擎输出 | 不参与训练、加词、阈值特判或生成训练样本 |

另外还有两类**运行时资源**。全拼组词用 [288,992 对相邻汉字](#全拼组词表)，短词查询用 [157,425 条读音索引](solo/SHORT_WORDS.md)。它们会影响候选集合。报告实验时，除了模型摘要，也要保留词库与索引版本。

### 怎样数清训练量

下面按 [base](weights/base-schedule.json) 和 [extend8](weights/extend8-schedule.json) 两份历史计划的分片标识去重。第二阶段继续读旧数据，每个分片只计一次。表中百分比是**抽样概率**。

| 分片 | 个数 | 计划记录的字符数 | 首轮抽样 | 追加训练抽样 |
|---|---:|---:|---:|---:|
| 首批对话 `chat` | 7 | 130,445,618 | 34% | 13% |
| 首批网页 `web` | 32 | 640,000,206 | 66% | 6% |
| 追加对话 `talk` | 4 | 60,710,918 | — | 12% |
| 追加网页 `more` | 32 | 640,000,189 | — | 69% |
| 合计 | 75 | 1,471,156,931 | 100% | 100% |

例如首轮对话只占该轮字符的约 17%，却有 34% 的抽样机会。[训练器](solo/train_lm.py)可以多次读到同一片段。[八阶段归档](#已发布权重的训练过程与版本演进)的前两步累计预测了 2,250,012,327 个目标位置，包含重采样和结束符。分片字符数、实际预测次数和后续教师模型的训练预算分别计量。

<details>
<summary>用 Python 标准库复核分片统计，无需下载语料</summary>

在仓库根目录执行。计划按读取轮次记录，同一分片可能多次出现。如果直接把每轮的字符数相加，就会重复计数。下面先确认每次遇到同一标识时，摘要和字符数都相同。

```sh
python3 - <<'PY'
import json
from pathlib import Path

seen = {}
for stage in ('base', 'extend8'):
    plan = Path('Training/weights') / f'{stage}-schedule.json'
    for source, epochs in json.loads(plan.read_text()).items():
        shards = seen.setdefault(source, {})
        for epoch in epochs:
            for key, meta in epoch.items():
                previous = shards.setdefault(key, meta)
                assert previous == meta, (source, key)
for source, shards in seen.items():
    print(source, len(shards), sum(m['chars'] for m in shards.values()))
PY
```

</details>

**如何读清单**　[training.json](weights/training.json) 的文件摘要可核对当前成品，里面的八个训练阶段记录的是早期六层 `QPCAUS01`。上表只解释这批历史数据。当前八层 `QPCAUS10` 的蒸馏过程另见[训练方法](#从零训练与蒸馏)。仓库没有公开每轮原始语料和教师检查点，无法从分片计划推算最终模型见过的全部句子。

### 一组候选如何产生

以自拟句「过了小桥，前面有一座公园」为例。以下两行演示人工制作的小样本，候选次序仅作说明。

```jsonl
{"context":"过了小桥，前面有一座","choices":["公元","公园"],"target":"公园"}
{"context":"考古队推测古城始建于","choices":["公元","公园"],"target":"公元"}
```

1. **记录来源并清洗。** 保留来源文档 ID。历史 v2 对话每段最多一句，网页只看前 3,000 字、每篇最多五句。简体化，过滤网址、数字、广告和重复串，保留 5–23 字片段。网页只抽取首个指定文件的前 300 个行组，具体数据版本见[来源和许可](CORPUS.md#来源和许可)。
2. **用完整句子标音。** 例如「银行」和「行走」中的「行」读音不同。保留原句来消歧，再截取目标对应的拼音。例子里目标的键串都是 `gongyuan`，送给引擎的上文到目标之前为止。
3. **按相同键串生成干扰项。** 保留基础引擎自然返回的至多八项及其顺序。候选不含目标时记一次漏召回。强行把正确答案放回列表会高估可达的准确率。只有一个正确候选时，组内也学不到相对偏好。
4. **检查隔离。** v2 用目标拼音的稳定哈希分组，舍弃同一文档落入另一组的片段，复查文档 ID、规范化句子和目标键串的跨组交集。上面两行应在同一组。还要排除固定评测题，另抽查近似转载、同义改写和多音字。精确去重无法排除所有近似重复。
5. **按用途保存。** 审计文件保存 `id / context / keys / target / choices`，另表记录来源。喂给 `solo.train8` 时只导出符合要求的三个字段，保留完整验证集和测试集用于端到端评估。不要导入个人历史、剪贴板、宿主文档或本机扩充词典。

### 为什么训练集看起来更容易

对历史 v2 的三个 JSONL 文件逐行计数并核对了清单 SHA-256。以下是**原始候选顺序**的命中数，尚未应用语言模型。详细筛选过程见[语料统计](CORPUS.md#筛选前后)。

| 划分 | 总组数 | 有上文 | 首位命中 | 前三命中 | 前八命中 | 目标缺失 | 唯一候选即目标 |
|---|---:|---:|---:|---:|---:|---:|---:|
| 训练 | 1,000,000 | 852,262 | 663,195 | 854,426 | 1,000,000 | 0 | 0 |
| 验证 | 68,317 | 55,215 | 27,584 | 34,984 | 41,061 | 27,256 | 1,742 |
| 测试 | 68,857 | 55,730 | 27,735 | 35,084 | 41,203 | 27,654 | 1,584 |

训练集专门挑出了目标在场、至少有一个竞争项的组。测试集保留自然分布，包括一组空列表。对这份固定测试列表，首位命中率为 **27,735 / 68,857 ≈ 40.28%**。即使每次都把已经出现的目标移到第一，也只能达到 **41,203 / 68,857 ≈ 59.84%**。如果只在召回成功的题上算，会得到 **27,735 / 41,203 ≈ 67.31%**。三者分别回答「整体答对多少」「只换顺序最多能到哪里」「拿到正确候选后排得怎样」。

## 三组续训实验

先看一次预测。运行开头的 `score` 命令，或用下方脚本比较同一对候选。这里用发布的 FP32 权重，给定上文，依次把候选已经出现的字送回模型，取目标字分数的平均值。`predict` 这条路径不加句末分。分数越高越好，负数也可以排第一，不能直接读成概率。

| 上文 | 编译 | 变异 | 首选 |
|---|---:|---:|---|
| 空 | −6.0188 | −6.3819 | 编译 |
| 病毒发生了 | −6.0162 | −2.1457 | 变异 |
| 这段代码还没有 | −3.8593 | −6.5685 | 编译 |

再做一个只改变训练数据类型的实验。沿用开头创建的 `py` 和 `PYTHONPATH`，在仓库根目录执行。每组重新加载相同的发布权重，创建独立输出目录。三组优化步数相同，混合组每步读取两批，计算量更大。

```sh
lab=$(mktemp -d build/learn.XXXXXXXX)
tune_zizai() {
  name=$1
  shift
  "$py" -m solo.train8 train --steps 3 --batch 4 --seed 20261225 \
    --lr 5e-6 --device cpu --out "$lab/$name" "$@"
}
tune_zizai text --corpus Training/examples/sentences.txt
tune_zizai rank --rank Training/examples/ranking.jsonl
tune_zizai both --corpus Training/examples/sentences.txt --rank Training/examples/ranking.jsonl
```

读 [train8.py](solo/train8.py) 时，可以先看三个函数。

- `language_loss` 用前面的字预测下一个字。标签 ID 至少为 4 才计入交叉熵，另加自归一化损失。标点分隔可以影响后续预测，填充和控制符不当作普通目标字。
- `ranking_loss` 只比较同一组候选。每项平均分乘以「组内平均字数的 0.85 次方」，再按正确项的位置计算交叉熵。长词中的一个错字容易被其余字的高分稀释，这个缩放会放大组内分差。
- `fine_tune` 在混合组中把两项损失直接相加。AdamW 的两个动量系数为 0.9 和 0.98，权重衰减为 0，梯度范数上限为 1。换数据前先看两项损失的量级，同为系数 1 也可能有一项主导更新。

**测量方法**　逐组计算 `正确项分数 − 最高错误项分数`。正数表示正确项独占第一，负数表示至少有一项超过它。最小值能找出最容易翻转的那一组。

```sh
"$py" - "$lab" <<'PY'
import json, sys, torch
from pathlib import Path
from solo.train8 import FP32, VOCAB, load_model, predict

torch.set_num_threads(2)
lab = Path(sys.argv[1])
groups = [json.loads(s) for s in Path('Training/examples/ranking.jsonl').read_text().splitlines()]
for name in ('start', 'text', 'rank', 'both'):
    model = load_model(FP32 if name == 'start' else lab/name/'model.safetensors', VOCAB).eval()
    gaps = []
    for g in groups:
        scores = dict(predict(model, g['context'], g['choices']))
        gold = scores.pop(g['target'])
        gaps.append(gold - max(scores.values()))
    print(name, sum(v > 0 for v in gaps), round(sum(gaps)/len(gaps), 4), round(min(gaps), 4))
    for ctx in ('', '病毒发生了', '这段代码还没有'):
        print(ctx, predict(model, ctx, ['编译', '变异']))
PY
```

在 Apple Silicon、Python 3.12.13、PyTorch 2.8.0 的 CPU 环境实跑，分数保留四位小数。不同的数学库和线程设置可能使末位变化。

| 起点或处理 | 8 组中独占第一 | 平均分差 | 最小分差 |
|---|---:|---:|---:|
| 发布权重 `start`（`Zizai-1`） | 8 | 4.5155 | 1.7513 |
| 只读文本 `text` | 8 | 4.5168 | 1.7490 |
| 只学候选 `rank` | 8 | 4.5834 | 1.9950 |
| 两者一起 `both` | 8 | 4.5253 | 1.8042 |

四行首选全对。纯文本组平均分差微增了 0.0013，最小分差反而减少了 0.0023。候选组在见过的例子上拉开了差距。**这八题只能检查训练是否起作用。** 下一步要换一批没参与训练的键串，并对比量化后完整引擎的输出。若要比较训练效率，还应固定总训练字数或机器时间并重复多个随机种子。

## 从零训练与蒸馏

### 可以直接跑的三阶段教学实验

下面从随机权重训练较早的八层 `ModernLM-8M`，复用上面的虚拟环境和仓库样例。每个命令读取前一步产物，不依赖历史训练目录。

```sh
export PYTHONPATH=Training OMP_NUM_THREADS=1
lab=$(mktemp -d build/from-scratch.XXXXXXXX)
"$py" -m solo.pretrain_modern8 --device cpu --out "$lab/pre" --steps 10 --batch 4
"$py" -m solo.fit_modern8 --device cpu --weights "$lab/pre/modern8_fp32.pt" \
  --out "$lab/fit" --steps 15
"$py" -m solo.preference_qat8 --device cpu --weights "$lab/fit/modern8_fit_fp32.pt" \
  --out "$lab/qat" --steps 20
head -c 8 "$lab/qat/Smart/lm.qpc"
wc -c "$lab/qat/Smart/lm.qpc"
```

| 阶段 | 实际做的事 | 建议检查 |
|---|---|---|
| [预训练](solo/pretrain_modern8.py) | 给片段加起止符，预测后续字符和结束位置，同时让全词表归一化常数保持稳定 | 本次 10 步累计 510 个有效目标。第 1、8、10 步的交叉熵分别为 9.4389、8.1414、8.4070，来自不同批次，不能把末两步的回升当作验证集退步 |
| [候选精调](solo/fit_modern8.py) | 同一上文下比较候选，冻结一份起点模型约束漂移。对通过完整性判断的组，字符与结束符两路损失权重分别为 0.35、0.65 | 看 `is_eos_complete_group`。词语片段常常还没说完，如果每个切口都要求停句，模型会学到错误的结束位置 |
| [偏好与量化感知训练](solo/preference_qat8.py) | 让合意项胜过最强竞争项，在前向计算中模拟 INT8 舍入，反向更新浮点参数 | 本次从第 5 步开始模拟量化，平均第 10、15、20 步权重，得到 `modern8_pref_soup_fp32.pt` 和 `Smart/lm.qpc` |

**检查文件头。** 这条路线实测导出 `QPCAUS06`，7,914,240 个参数、8,079,392 字节。发布模型的文件头是 `QPCAUS10`，多 334 个参数。要继续训练发布版，请选[从已有模型开始](#从已有模型开始)。用 `--random-init` 也会创建前一代骨架。

### 怎样教模型处理难分的候选

偏好脚本支持给候选按顺序打 0–5 分。举例说，若三项是 `[3, 5, 1]`，原首选下标 `base_top1=0`，那么第二项胜出，领先次优项 2 分。

1. 先过滤意见不明确的组。最高评分低于 3，或前两名相差不足 0.25，就跳过。将评分除以 0.85 再取 softmax，次优项仍保留一部分概率。
2. 目标分差为 `min(0.48, 0.18 + 0.10 × 评分差)`，本例为 0.38。如果模型实际只领先 0.10，就还差 0.28。新首选推翻了原首选，这部分惩罚再乘 1.65。只给 `target` 时脚本用 5 和 1.5 构造评分，并假定原首选在第 0 项，制作样本时要保留原顺序。
3. 对需要量化的矩阵逐行取最大绝对值，除以 127 得到缩放系数，舍入并限制在 −127 到 127，再恢复到浮点尺度参与计算。这样训练时就能观察舍入对小分差的影响。导出后仍需逐题对照 FP32 与 INT8，特别记录首选翻转的组。

### 发布模型多做了哪些训练

以下概括当前 `Mac 1.1.0` 随包模型 **`Zizai-1`** 及历代 `QPCAUS10` 的核心训练工序（完整五阶段细节与数据图表见 **[ZIZAI_1_TRAINING.md](ZIZAI_1_TRAINING.md)**、演进脉络见 [MODEL_HISTORY.md](MODEL_HISTORY.md)、试错复盘见 [TRAINING_LESSONS.md](TRAINING_LESSONS.md)）。相关大教师权重与完整训练批次未随仓库发布。

- **百亿零重复多域预训练（WSD + Muon + 多步预测）。** 在严格剔除所有评测集并完成分句级精确去重的 **`104.6 亿`** 真实目标位置（45% 规范书面与百科 + 35% 高质量网页 + 15% 日常口语 + 5% 完整词典词条）上，采用二维矩阵正交化优化器 Muon 与 **WSD（预热—恒定巡航—余弦退火）+ 轨迹权重平均（SWA）** 训练，并挂接额外的 `t+2` 多步前瞻预测头（导出时无损剥离，推理端零额外开销）。
- **35.4M + 48.3M 异构双超级教师四阶段蒸馏。** 早期 `1.0.5` 版曾使用约 `15.98M` 教师蒸馏；`Zizai-1` 进一步构建了 **`35.4M` 深窄型（12 层 × 512 宽）** 与 **`48.3M` 宽深型（10 层 × 640 宽）** 两款互补大教师（集成全词表损失低至 `3.5050 nats`），联合监督 12,288 全词表分布 KL（`T = 1.5–1.6`）与真实拼音候选树逐字 + `<eos>` 完结分支 KL（`T = 1.3–1.4`）。
- **只输入后半句的特权语境蒸馏。** 训练时大教师看到完整前文和后半句，8M 学生从 `<bos>` 开始只看到后半句，学习缺少前文时仍可推断的承接搭配；实际评估同样清空上文。
- **锁定 INT8 网格零漂移校准（Locked-INT8 Calibration）。** 先将全部 57 个二维量化线性层的 INT8 整数矩阵与缩放系数彻底冻结为最终 `lm.qpc` 字节，再在真实 INT8 前向下精确微调剩余浮点门控、RMSNorm 与偏置参数，消除 FP32 → INT8 导出落差。

### 训练与验证损失

下图来自架构选型实验，展示八层、宽度 256 的 `L8_d256_H8x2`。每组架构记录了 7 个训练进度点，覆盖 1,500 万到 2.4 亿 token。**这批数据不含发布模型 `QPCAUS10` 最后一轮蒸馏的损失曲线。**

![8M 架构实验中，训练交叉熵从 5.3232 降至 3.8413，验证交叉熵从 4.6985 降至 3.9930](figures/loss-8m.png)

[交互图（12 组架构）](figures/loss.html) · [矢量图](figures/loss-8m.svg) · [84 条 CSV 记录](figures/loss.csv) · [实验原始数据](solo/scaling_dhl8_results.json)

在 GitHub 打开交互图文件后，点击 **Download raw file**，用浏览器打开下载的 HTML 即可离线切换架构。CSV 中的 `milestone_M` 是计划记录点，单位为百万 token，`tokens` 是处理完当前批次后的实际累计数量。

- **为什么第一个点训练损失更高**　`train_ce` 是上次记录以来的平均交叉熵，首个区间包含模型刚开始学习时的预测。`val_ce` 则在区间结束后，用当时的模型对固定验证集计算。两者统计的时间范围不同。
- **训练到后面还有多少收益**　从 1.5 亿到 2 亿 token，验证交叉熵下降 0.0550。随后再训练 4,000 万 token，下降 0.0157。换算到每 1,000 万 token，降幅从 0.0110 缩小到约 0.0039。验证损失仍在下降，仅凭这七个点无法确定最佳停止时间。
- **损失下降后还要看选词**　同组实验在 6,000 万、1.5 亿和 2.4 亿 token 时的排序指标分别为 62.0576%、63.9709% 和 64.5107%。其他记录点未测该指标，在 CSV 中留空。

### 怎样在体积和效果之间选择

从 [12 组试验原始结果](solo/scaling_dhl8_results.json)取相同 2.4 亿训练位置处的四行。`val_ce` 是验证交叉熵，越低越好。`rank_qe` 是该实验的排序指标，越高越好。它与下文离线输入法题库的首选率不能互换。

| 配置 | val_ce | rank_qe | 每位置 KV 缓存 |
|---|---:|---:|---:|
| 旧式六层，宽 256 | 4.0361 | 64.2170% | 6,144 B |
| 八层，宽 256，8 个查询头和 2 个键值头 | 3.9930 | 64.5107% | 2,048 B |
| 十四层，宽 192，6 个查询头和 2 个键值头 | 3.9938 | 64.6460% | 3,584 B |
| 约 16M 参数，八层，宽 384 | 3.8975 | 65.1951% | 3,072 B |

KV 缓存保存前面字符的键和值，让后续计算重用。按表中每元素 2 字节计算，八层方案每位置用 `2 × 8 层 × 2 个键值头 × 32 维 × 2 字节 = 2,048 字节`。十四层方案多用 75% 缓存，排序指标只高 0.1353 个百分点。选择部署配置还需要测设备上的实际延迟、峰值内存与耗电。

## 从训练日志追到发布权重

下表按实验分开列出能核对的数字。读曲线时，先看纵轴衡量的是预测下一个字的难度，还是从候选中选出正确答案的能力。

| 实验 | 可下载的记录 | 单位和方向 |
|---|---|---|
| 六层 `QPCAUS01` 两阶段预训练 | [449 条训练记录](figures/pretraining-ce.csv) | 区间平均交叉熵，越低越好 |
| 12 组架构对照 | [84 条记录](figures/loss.csv) | 训练和验证交叉熵，另有部分排序结果 |
| 八层 `QPCAUS06` 长程预训练 | [15 个验证点](figures/modern8-progress.csv) | 固定候选的排序指标，越高越好 |
| 初版 `QPCAUS10`（`1.0.5`）精调和蒸馏归档 | [107 条评估记录](figures/qpcaus10-ranking.csv) | 模拟 INT8 后的排序指标，含 39 次按步评估、3 次初始化、60 次试验和 5 次阶段选择 |
| **`Zizai-1`（`1.1.0`）百亿预训练与双教师蒸馏** | [完整轨迹图与阶段表](ZIZAI_1_TRAINING.md) | 20,000 分句 `val_ce`（降至 `3.7472`，INT8 `3.7602`）与候选排序率 `qe`（升至 `66.40%`） |
| 公开的 `QPCAUS10` 浮点权重 | [重新测量交叉熵](#用公开题测量发布权重的交叉熵) | 同一批目标字的全词表交叉熵，越低越好 |

### 两阶段预训练的真实曲线

![早期六层模型的初始训练和追加训练，横轴均从各自阶段的起点计数](figures/pretraining-ce.svg)

初始训练共 125,311 步，最后一个记录区间的交叉熵为 3.8111。追加训练共 83,089 步，最后一个区间为 3.8156。追加训练更换了语料配比，不能直接用两个终点判断模型退步。图中前几次记录非常密集，初始训练第 1、10、50、500、1,000 步的交叉熵依次为 9.4497、9.0579、8.5036、6.1993、5.1018。

[CSV](figures/pretraining-ce.csv) 按日志原精度保留每个区间的起止位置、字符交叉熵、归一化偏差的均方根、裁剪前梯度范数与学习率。统计整个阶段时，用每行的 `end_token_inclusive − start_token_exclusive` 作权重。直接求各行均值会放大初期短区间的影响。计算逻辑见 [train_lm.py](solo/train_lm.py) 和 [loss.py](solo/loss.py)。

### 增加数据以后怎样看收益

八层预训练的[长程记录](figures/modern8-progress.csv)覆盖约 1.5 亿到 22 亿个预测位置。这里的 `qual_b30` 是四个开发集带结束符打分的首选率等权平均，`clean_b30` 只平均其中三个常规集合。`b0` 不计结束符，`b30` 将结束符权重设为 0.30。

| 累计训练量 | 四组平均 `qual_b30` | 三组平均 `clean_b30` |
|---|---:|---:|
| 1.5 亿 | 62.3939% | 63.1486% |
| 6 亿 | 63.3100% | 64.1718% |
| 7.5 亿 | 63.0771% | 63.8797% |
| 12 亿 | 63.4000% | 64.2184% |
| 18 亿 | 63.9977% | 64.8612% |
| 21 亿 | 64.1738% | 64.9603% |
| 22 亿 | 64.1916% | 64.9729% |

例如，训练量从 6 亿增至 7.5 亿时，四组平均分短暂回落。最后约 1 亿个位置只增加 0.0178 个百分点。训练位置里有重采样和控制符，不能据此推算新增 1 亿个独立汉字的效果。要检验扩充数据的收益，可以让两组从同一权重起步，固定学习率、训练位置数和抽样规则，一组重放旧语料，一组把部分旧语料换成经过去重的新语料。比较相同验证集上的交叉熵和八类候选表现。

### 后半句蒸馏如何选择权重

在后半句任务中，用户只打后几个字，模型看不到原句前半段。训练时先让教师分别在有前文和无前文两种条件下评分，再把两份候选概率和正确答案按 44%、42%、14% 混合。学生只从 `<bos>` 开始预测。该分支的温度为 1.35，字符和结束符两路损失的权重分别为 0.30 和 0.70。普通候选重放与整字表蒸馏使用各自的温度。

![后半句专项训练中，通用综合分和无上文首选率的变化与最终选定值](figures/qpcaus10-ranking.svg)

通用指标 `exact_int8_rt = 0.18 × q0 + 0.82 × qe`。`q0` 与 `qe` 分别是不计和计入结束符时，三个集合各自首选率的等权平均。三个集合各有 68,317、20,298 和 10,000 组，目标没召回也计错。另有 9,082 组标点边界开发题，单列观察。`rt` 在这里是评分字段，不代表响应时间。`suffix_bos_qe` 从边界和常规开发题中筛出 2,903 组，在清空上文后比较候选，属于选模型用的开发指标。

| 训练阶段 | 实验步数 | 阶段选定的通用综合分 |
|---|---:|---:|
| 新结构初始化与量化精调 | 900 + 480 | 66.2388% |
| 16M 教师蒸馏 | 750 | 66.2388% |
| 纯蒸馏 | 450 | 66.2397% |
| 扩展候选分片蒸馏 | 2,000 | 66.2397%，保留起点 |
| 后半句专项蒸馏 | 1,600 | 66.2334% |

**为什么没选最后一步？** 后半句首选从 2,434 组提高到第 1,600 步的 2,442 组，但通用分下降了约 0.033 个百分点。训练脚本按下式选择检查点及权重组合。变化量用 0–1 的比例计算。

```text
选择分 = 通用分变化 + 0.25 × 后半句分变化
       + 8 × min(0, 通用分变化 + 0.00015)
```

最终选定的组合答对 2,436 组，比起点多 2 组，通用分下降约 0.006 个百分点。这样的差异很小，仍要独立复测。[逐次记录](figures/qpcaus10-ranking.csv)中 `kind=step` 表示按步评估，`trial` 包括初始化参数试验、插值与权重平均，`selected` 表示每阶段最后保留的结果。空字段表示当次日志没有输出该指标。`objective` 是选择分，不是训练损失。

### 怎样确认这些记录属于哪份模型

以下三步对应上方 `qpcaus10-ranking.csv` 归档的初版 `1.0.5` `QPCAUS10` 权重；当前 `1.1.0` 随包 **`Zizai-1`** 权重（FP32 `e4170dbf…` → INT8 `74e2b567…`）同样通过 `solo.train8 verify` 与下方[文件校验](#文件校验)逐字节闭环核对，其五阶段演化记录见 **[ZIZAI_1_TRAINING.md](ZIZAI_1_TRAINING.md)**。

1. 在 `1.0.5` 归档中，取后半句蒸馏选定的 FP32 检查点，用[公开导出代码](solo/modern_model.py)的 `export_qpcaus10` 重新生成 INT8 文件，得到历史摘要 `561dd6813125d569265d6695acb8fd25076747ef8db3468f7651511ead4c5f8a`。
2. 在当前 `1.1.0`（`Zizai-1`）中，[训练清单](weights/training.json)的 `post_training` 与 `direct_names` 记录了从锁定 INT8 校准检查点（`fe9b68d4…` / INT8 `37a98e5e…`）经 `mark8`（`96762d8f…` / INT8 `9d16ce3d…`）再到 `name8` 生成当前发布权重（`e4170dbf…` / INT8 `74e2b567…`）的完整父子哈希链。清单中沿用的早期阶段名仅用于兼容历史校验结构，不能单独用来推断模型代次。
3. 当前发布 FP32 再运行 `solo.native` 导出，可逐字节重建[文件校验](#文件校验)中的 `74e2b567…`。原始教师与中间检查点未随仓库分发。

### 用公开题测量发布权重的交叉熵

为补充一个可以重复测量的基准，以下用同一份公开题和同一套前向计算评估多个 FP32 检查点。这里直接给模型正确的前缀，逐字计算目标在 12,288 个符号中的负对数概率。只累计目标字，排除上下文、填充和结束符，最后除以目标字总数。此值不包含词库召回、候选比较和量化。

| 检查点 | 公开开发集，736 题 / 3,793 字 | 公开留出集，184 题 / 940 字 |
|---|---:|---:|
| `1.0.5` 归档：后半句专项前 | 3.733393 | 3.698711 |
| `1.0.5` 归档：后半句专项选定 | 3.737474 | 3.702554 |
| `1.0.5` 归档：发布 FP32 | 3.737588 | 3.702873 |
| **`1.1.0` 当前发布：`Zizai-1` FP32** | **3.753539** | **3.742901** |

如表所示，无论是 `1.0.5` 的后半句专项蒸馏，还是 `1.1.0`（`Zizai-1`）的四阶段双教师候选树蒸馏 + `<bos>` 后半句特权蒸馏 + 锁定 INT8 校准，在针对同音竞争项拉开决策边界并消除 `<bos>` 句首偏置后，这 920 道小样本上的无约束全词表逐字交叉熵都会比纯语言建模阶段略高约 `0.01～0.04 nat`，而在 20,000 条独立验证分句上的整体 `val_ce`（`3.9074 → 3.7602`）以及下方公开 1,000 题、40,715 题端到端首选命中率上均显著提升（公开留出集首选达 `89.00%`）。使用这张表时还要注意，公开题规模小、已反复检查，而且目标中含词表外字符的 80 题整题跳过。下文的输入法评测仍对全部 1,000 题判分。

<details>
<summary>复跑表格最后一行，沿用开头创建的 Python 环境</summary>

```sh
export PYTHONPATH=Training
"$py" - <<'PY'
import csv
import torch
from torch.nn.functional import cross_entropy, linear
from solo.train8 import FP32, VOCAB, dense, fields, load_model, vocabulary

torch.set_num_threads(2)
ids = vocabulary(VOCAB)
model = load_model(FP32, VOCAB).eval()

@torch.inference_mode()
def measure(split):
    with open(f'MobileBench/suite/{split}.tsv', encoding='utf-8') as f:
        rows = list(csv.DictReader(f, delimiter='\t'))
    pairs = [fields(r['context'], r['target'], ids, max_ctx=32)
             for r in rows if r['target'] and all(c in ids for c in r['target'])]
    n, loss = 0, 0.0
    for i in range(0, len(pairs), 32):
        chunk = pairs[i:i + 32]
        width = max(len(left) + len(right) - 1 for left, right in chunk)
        assert width <= 64
        x, mask = dense(chunk, width, 'cpu')
        h = model.hidden(x[:, :-1])[mask]
        logits = linear(h, model.emb.weight, model.bias)
        y = x[:, 1:][mask].long()
        loss += cross_entropy(logits, y, reduction='sum').item()
        n += y.numel()
    print(split, len(rows), len(pairs), n, f'{loss / n:.6f}')

for split in ('dev', 'holdout'):
    measure(split)
PY
```

</details>

## 公开题库实测

### 当前发布版（`Mac 1.1.0`，构建 53，`Zizai-1`）实测结果

用当前默认公开词库、随包 **`Zizai-1`**（`QPCAUS10`）权重与[下方命令](#在-mac-上复跑公开题)在 Mac 上实测 [dev.tsv](../MobileBench/suite/dev.tsv)（800 题，760 种键串）与 [holdout.tsv](../MobileBench/suite/holdout.tsv)（200 题，190 种键串，两组键串交集为空）。两轮均等待完整排序，不加载个人学习或导入词库。智能模式在 1,000 题中首选命中 **860 题（86.00%）**，比基础模式净增 **165 题**（其中 186 题由错变对、21 题由对变错）；公开留出集 200 题首选命中 **178 题（89.00%）**。

| 划分 | 模式 | 首选 | 前三 | 前八 |
|---|---|---:|---:|---:|
| 开发集 800 题 | 基础 `base` | 553（69.13%） | 630（78.75%） | 645（80.63%） |
| 开发集 800 题 | 智能 `settled`（`1.1.0`） | **682（85.25%）** | **730（91.25%）** | **745（93.13%）** |
| 留出集 200 题 | 基础 `base` | 142（71.00%） | 157（78.50%） | 160（80.00%） |
| 留出集 200 题 | 智能 `settled`（`1.1.0`） | **178（89.00%）** | **184（92.00%）** | **187（93.50%）** |

- **基础 `base`** 逐键调用词库引擎，取最后一次的展示结果。**智能 `settled`** 给完整键串做一次智能计算，允许最多 2 秒的诊断等待。它同时启用候选补充与重排，差值包括两部分贡献。延迟需另做逐键测试。
- **命中规则** 要求候选文字等于目标，且该候选覆盖整个键串。例如，排在第 3 位同时计入前三和前八。目标缺失记错，分母始终含全部题。探针只收到题号、上文与键串，答案留在评分脚本中。每题独立，「个性化学习」一栏只测首次输入。
- **如何判断代价** 开发集首选新增 147 题，原先答对的有 18 题变错，净增 129 题；留出集新增 39 题、退步 3 题，净增 36 题。留出集已公开并多次评估，调参应另备未见样本。

### 各类题目的得失（`Mac 1.1.0` / `Zizai-1`）

下表均为命中题数，每格从基础模式指向 `1.1.0` 智能模式。

| 类别 | 开发题数 | 开发首选 | 开发前八 | 留出题数 | 留出首选 | 留出前八 |
|---|---:|---:|---:|---:|---:|---:|
| 日常聊天 | 120 | 82 → 113 | 86 → 114 | 30 | 24 → 29 | 24 → 29 |
| 长句输入 | 120 | 57 → 112 | 57 → 112 | 30 | 15 → 27 | 15 → 27 |
| 简拼混拼 | 96 | 75 → 76 | 82 → 86 | 24 | 14 → 21 | 15 → 21 |
| 拼音纠错 | 96 | 75 → 74 | 91 → 90 | 24 | 21 → 21 | 23 → 23 |
| 上下文理解 | 80 | 37 → 71 | 79 → 80 | 20 | 10 → 20 | 20 → 20 |
| 姓名地名 | 64 | 54 → 54 | 64 → 64 | 16 | 11 → 12 | 14 → 15 |
| 专业词汇 | 80 | 73 → 78 | 78 → 80 | 20 | 20 → 20 | 20 → 20 |
| 中英文混输 | 64 | 56 → 55 | 56 → 56 | 16 | 14 → 14 | 14 → 14 |
| 新词热词 | 40 | 30 → 31 | 33 → 36 | 10 | 7 → 9 | 7 → 9 |
| 个性化学习 | 40 | 14 → 18 | 19 → 27 | 10 | 6 → 5 | 8 → 9 |

**把每道题从哪里来、到哪里去数一遍。** 下面把两份公开题（共 1,000 题）合起来看。行表示基础模式下目标所在位置，列表示启用 `1.1.0` 智能模式后的位置。

| 基础模式 | 智能第 1 位 | 智能第 2–8 位 | 智能前八未命中 | 合计 |
|---|---:|---:|---:|---:|
| 第 1 位 | 674 | 16 | 5 | 695 |
| 第 2–8 位 | 63 | 46 | 1 | 110 |
| 前八未命中 | 123 | 10 | 62 | 195 |
| 合计 | 860 | 72 | 68 | 1,000 |

新增的 186 道首选中，**123 道原先连前八都没进**（依靠神经词格同步束搜索、混拼扩展与拼写修复新召回）。换成只重排原前八的实验，这 123 道就没有机会答对。

**只去掉上文再跑一次。** 固定 `1.1.0` 智能模式、键串与目标。开发集 80 道带上文的题，清空上文后首选、前三、前八为 `37、77、79`，恢复上文后跃升至 **`71、79、80`**；留出集 20 道带上文的题，清空上文后为 `10、19、20`，恢复上文后达到 **`20、20、20`（20 题全中）**。这说明上文主要决定同音词谁排第一，也说明测「只打后半句」时必须明确有没有传入前文。

<details>
<summary>历史对照归档：`1.0.5`（旧版 `QPCAUS10`）与 `1.0.8` 二字纠错调整记录</summary>

在 `1.0.5`（构建 40）上，开发集智能模式首选 / 前三 / 前八为 `683 / 729 / 741`，留出集为 `175 / 182 / 188`（合计首选 `858 / 1,000`）。随后在 `1.0.8` 之前修正了[拼写搜索](../Sources/VariantRanker.hpp)中二字纠错首选本身的键盘纠错依据（对照 `34d0146`）：开发集拼音纠错从 `70/96` 升至 `75/96`（开发集总首选 `683 → 688`），20,352 题八类诊断总首选从 `11,014` 升至 `11,034`（全部来自键盘错拼 `1,773 → 1,793`）。升级至 `1.1.0`（`Zizai-1` + 联动重训 38 维 `VariantMLP` 与解码召回升级）后，公开留出集进一步从 `175` 提升至 `178`（`89.00%`），20,352 题八类诊断总首选进一步跃升至下文的 **`11,260`（`55.33%`）**。

</details>

### 在 Mac 上复跑公开题

用默认 `./build.sh` 构建，保留构建目录里的 `SmartRanker.o`。在仓库根目录执行下面整段，使用 Python 3.12 与系统编译器，无需安装输入法。每组三个数依次是首选、前三和前八的命中数。当前代码需要单独编译 `Candidate.m`，脚本也兼容尚未拆出该文件的历史版本。

<details>
<summary>展开完整命令，包含逐题判分、分组统计和去掉上文的对照</summary>

```bash
set -e
./build.sh
mkdir -p build
lab=$(mktemp -d build/public-replay.XXXXXXXX)
candidate=()
if [ -f Sources/Candidate.m ]; then candidate=(Sources/Candidate.m); fi
clang -std=c11 -ISources -O2 -fobjc-arc -Wall -Wextra -Werror \
  -framework Foundation -framework Accelerate -lc++ -lsqlite3 \
  "${candidate[@]}" Sources/Engine.m Sources/English.m Sources/Learning.m \
  build/SmartRanker.o MobileBench/probe.m -o "$lab/probe"
python3.12 - "$lab" <<'PY'
import csv, json, subprocess, sys
from pathlib import Path

lab = Path(sys.argv[1])
def replay(rows, mode, context=True):
    request = lab / 'input.tsv'
    with request.open('w', encoding='utf-8') as out:
        for r in rows:
            ctx = r['context'] if context else ''
            print(r['id'], '', ctx, r['keys'], '', sep='\t', file=out)
    data = subprocess.check_output([lab/'probe', 'build/QingPin.app/Contents',
                                    request, mode, '0'])
    ranks = []
    for r, line in zip(rows, data.splitlines(), strict=True):
        result = json.loads(line)
        assert r['id'] == result['id']
        ranks.append(next((i for i, c in enumerate(result['candidates'][:8], 1)
                           if c['text'] == r['target'] and
                           c['consumed'] == len(r['keys'])), 0))
    return ranks

def hits(ranks):
    return [sum(0 < i <= k for i in ranks) for k in (1, 3, 8)]

for name in ('dev', 'holdout'):
    with open(f'MobileBench/suite/{name}.tsv', encoding='utf-8') as f:
        rows = list(csv.DictReader(f, delimiter='\t'))
    a, b = (replay(rows, m) for m in ('base', 'settled'))
    print(name, len(rows), hits(a), hits(b))
    print('gains', sum(x != 1 and y == 1 for x, y in zip(a, b)),
          'losses', sum(x == 1 and y != 1 for x, y in zip(a, b)))
    for group in dict.fromkeys(r['group'] for r in rows):
        idx = [i for i, r in enumerate(rows) if r['group'] == group]
        print(group, len(idx), hits([a[i] for i in idx]), hits([b[i] for i in idx]))
    ctx = [r for r in rows if r['context']]
    print('no context', len(ctx), hits(replay(ctx, 'settled', False)))
PY
```

</details>

关键实现见 [probe.m](../MobileBench/probe.m)。要定位具体退步，可在计算 `a, b` 后加上以下循环，仅打印公开题号、类别和新名次，0 表示前八中没有满足条件的项。

```python
    for row, before, after in zip(rows, a, b, strict=True):
        if before == 1 and after != 1:
            print(row['id'], row['group'], after)
```

## 八类诊断与误差分析

用 `Mac 1.1.0`（构建 53，`Zizai-1`）发布包中的应用资源另跑一套 **20,352 题**的离线诊断（主基准集 `confirm`）。每个不同的键串只求一次稳定列表，无上文、无个人学习。按 [text_rank.py](../MobileBench/suite/text_rank.py) 比较前八候选的 NFC 规范化文字，不检查 `consumed`。原始题未随仓库发布，以下提供汇总，无法用上面的 1,000 道公开题重建。这两套题不应合并计算准确率。

| 题型 | 题数 | 首选（`1.1.0`） | 较 `1.0.5` 变化 | 前三 | 前八 | 在第 2–8 位 | 前八没有 |
|---|---:|---:|---:|---:|---:|---:|---:|
| 短词 · 2–4 字 | 2,000 | **1,582（79.10%）** | +11 | 1,761 | 1,826 | 244 | 174 |
| 长句 · 5–16 字 | 3,000 | **2,126（70.87%）** | +77 | 2,127 | 2,130 | 4 | 870 |
| 单字 | 1,000 | **540（54.00%）** | 0 | 778 | 930 | 390 | 70 |
| 键盘错拼 | 2,995 | **1,793（59.87%）** | +20 | 1,916 | 2,003 | 210 | 992 |
| 易混音 | 2,473 | **1,459（59.00%）** | +16 | 1,578 | 1,687 | 228 | 786 |
| 简拼 | 2,942 | **556（18.90%）** | +5 | 799 | 1,019 | 463 | 1,923 |
| 混拼 | 2,942 | **1,275（43.34%）** | +34 | 1,579 | 1,734 | 459 | 1,208 |
| 后半句单打 | 3,000 | **1,929（64.30%）** | +83 | 2,261 | 2,389 | 460 | 611 |
| **全部** | **20,352** | **11,260（55.33%）** | **+246** | **12,799** | **13,718** | **2,458** | **6,634** |

- **长句** 前八未命中从 `1.0.5` 的 945 题缩减到 **870 题**，同时只有 4 题停在第 2–8 位——说明一旦正确长句进入词格束搜索视野，`Zizai-1` 几乎都能将其排到第 1 位；剩余未命中的 870 题仍需从切分、多音字与词格搜索宽度入手。
- **后半句单打与混拼** 是本次提升最大的两项（分别净增 **+83 题**与 **+34 题**），直接受益于双超级教师 `<bos>` 后半句特权蒸馏、混拼 `*zh/*ch/*sh` 翘舌槽位精准对齐及二字混拼 `<eos>` 完结度打分。
- **单字** 有 390 题已经在第 2–8 位。无上文时多个同音字都可能成立，单一标准答案有局限。
- **四键简拼** 是简拼的子集，576 题中首选 163、前三 212、前八 235。只改这八项的排序最多能多答对 72 题，另外 341 题要先让目标进入前八。子集不能再加到总数里。
- **逐题得失核对** 与上一版基线（`11,014` 题）逐条配对对比，`1.1.0` 共 **672 题由错变对、426 题由对变错，净增 +246 题**（在另一套 20,363 题独立盲测集 `fresh` 上同样净增 **+241 题**，八大题型全线正增长或持平）。这能验证离线候选改进，无法替代浏览器切窗、首键、选词上屏或真机内存测试。

### 设计下一轮实验

参见[下一代 8M 设计](NEXT_8M.md)。在四键简拼前八未命中的 340 题中，77 题能拼出目标却未通过初筛。把片段上限翻倍后，目标前八名次逐题不变。

| 想回答的问题 | 固定哪些条件 | 只改什么 | 应记录的结果 |
|---|---|---|---|
| 词库有没有漏词 | 相同键串、上文、排序器、候选截断数 | 词库或一种组词策略 | 目标首次出现在哪一步、前八新增和丢失的题数 |
| 排序是否更好 | 缓存同一份候选集合与上文 | 评分权重 | 目标名次、最强竞争项、分差、成对胜负 |
| 量化是否改变结果 | 同一浮点检查点、字表、输入、结束符公式 | FP32 与 INT8 | 首选翻转数、分差变化、模型体积 |
| 用户是否更快看到正确答案 | 同一设备、构建、输入间隔和冷热状态 | 一项推理或调度改动 | 逐键中位数、P95、首选稳定时间、超时回退次数 |

保留代码版本、权重与数据摘要、随机种子、环境、训练步数、样本数和失败题号。先在开发集选方案，冻结后再看新留出集。重复评估过的题适合回归检查。汇报时同时给出八类分项、分母及退步数，小样本上多答对一道题也可能让百分比变化很大。

## 结构与打分

当前随包模型为 **`Zizai-1`**（架构骨架为 `ModernLMv2-8M`，定义见 [modern_model.py](solo/modern_model.py)，完整训练设计见 [ZIZAI_1_TRAINING.md](ZIZAI_1_TRAINING.md)，基础缩放律分析见 [MODERN_8M.md](MODERN_8M.md)）：一个带首层 Value 残差（`v0_logit`）、逐头输出门控（`head_gate`）与正字法字符直通残差（`emb_skip`）的现代字级因果 Transformer，共 **7,914,574 个可训练参数**。8 层，隐藏宽度 256，分组查询注意力 GQA（8 个查询头、2 个键值头，每头维度 32），融合 SwiGLU 前馈层（中间宽度 560）。采用前置 RMSNorm 与逐头 QK-RMSNorm、共享输入与输出字符嵌入、半切分旋转位置编码 RoPE（最大位置 64）。训练阶段在 `104.6 亿` 零重复目标位置上联合多步前瞻预测头（MTP `t+2`，导出时无损剥离）从零预训练，再经 `35.4M`（12L×512d）与 `48.3M`（10L×640d）异构双教师四阶段候选树蒸馏及锁定 INT8 零漂移校准。词表包含 12,284 个汉字和 4 个控制符（`<pad>`、`<unk>`、`<bos>`、`<eos>`）。运行时中文上文窗口为最近 **32 个字符**（同精度下每位置 KV 缓存为早期 6 层 GPT-2 的三分之一）。

1. **自归一化语言建模**：预训练在预测下一字与 `<eos>` 的交叉熵之外，加入 `0.04 × (logsumexp(logits) − 12)²`，使推理阶段无需计算 12,288 全词表 Softmax，仅对候选树上实际出现的字与 `<eos>` 做稀疏点积即可跨候选直接比较。
2. **双轨 `<eos>` 完整性打分**：对完整词句候选同时计算逐字累加分与句尾 `<eos>` 完结分 `(char_sum + 0.30 × eos_val) / (L + 0.30)`，有效抑制简混拼与整句末尾的未完结虚词残片；训练时仅对语义完整的短语/分句监督 `<eos>` 头（见 [fit_modern8.py](solo/fit_modern8.py)）。
3. **跨尺度教师蒸馏与量化感知精调**：预训练与微调中复用 `<unk>` 作为分句标点分隔符，配合 RoPE 学习最长 48 tokens 的跨分句上下文；难例精调中使用教师的逐字和结束符分数，并模拟 INT8 量化。发布模型的具体选取过程见[后半句蒸馏](#后半句蒸馏如何选择权重)。[偏好训练教学脚本](solo/preference_qat8.py)可单独演示量化感知训练。
4. **原生 Full-INT8 与 SIMD 推理**：通过[原生导出器](solo/native.py)导出为 `QPCAUS10` 按输出通道对称 INT8 权重（亦兼容 `QPCAUS09` 分组 INT4 与 `QPCAUS06`）。应用内[候选前缀树](../Sources/CandidateTree.hpp)共享上文和公共前缀，[原生推理](../Sources/NativeRanker.hpp)直接以 INT8 访存字符嵌入（省去 6.0 MiB FP16 常驻展开），调用 Apple Silicon Accelerate 做 FP16 矩阵乘法与 16 路 ARM64 SIMD SwiGLU 激活。主线程同步等待预算为 6 毫秒，Apple M2 实测全按键中位响应耗时约 `0.77 ms`。

## 已发布权重的训练过程与版本演进

下表沿用历史版本编号与当时的评测记录。跨版本的题库、输入方式和计时范围可能不同，请勿与上方实测直接相减。字在随包 8M 模型历经三代二进制架构演进（完整十二代痛点与评测对比见 **[MODEL_HISTORY.md](MODEL_HISTORY.md)**，`ModernLMv2-8M` 试错与解码器协同总结见 **[TRAINING_LESSONS.md](TRAINING_LESSONS.md)**，基础四阶段训练与 12 组缩放律定量分析见 **[MODERN_8M.md](MODERN_8M.md)**）：

| 代际与版本 | 格式标识 | 参数量 / INT8 体积 | 核心结构与训练升级 |
|---|---|---:|---|
| **`0.9.0 – 1.1.0`** | `QPCAUS01` | `7,905,280` / `8,132,640 B` | 6 层 MHA（20 字上文，GELU，Pre-LayerNorm）；`0.9.3` 统一单模型纠错，`1.0` 引入 `<eos>` 完结头，`1.1` 加入正字法最小对立训练 |
| **`1.2.0 – 1.3.1`** | `QPCAUS06`（`ModernLM-8M`） | `7,914,240` / `8,079,392 B` | 8 层 GQA 8/2（32 字上文，半切分 RoPE，RMSNorm + QK-Norm，SwiGLU `ff=560`），46% 书面语多域预训练 + 五轮难例 QAT + Model Soup；`1.3` 实现 INT8 字表直读与 macOS/iOS 双端（含九宫格）共享 |
| **实验对照（未发版）** | `QPCAUS09`（`ModernLMv2-10M`） | `9,984,334` / `6,887,616 B` | `Net2WiderNet` 扩宽至 `ff=896` + 主干分组 INT4 量化；实测 4-bit 舍入噪声会抹平全拼同音词 `0.1～0.3 nat` 细微序关系，未作为默认发布模型 |
| **历史 `1.4.0` / 独立版 `1.0.5 – 1.0.8`** | `QPCAUS10`（`ModernLMv2-8M` 初版） | `7,914,574` / `8,080,736 B` | 回归 Full-INT8，新增 `+334` 参数（首层 Value 残差 `v0_logit`、逐头门控 `head_gate`、字表直通 `emb_skip`）及训练期 `t+2` MTP 辅助头（导出剥离）；经 `16M` 双粒度蒸馏与 `<bos>` 后半句特权蒸馏，配合神经词格同步束搜索与双模态二元防误纠（`confirm` 长句 `68.3%`，总首选 `54.12%`） |
| **独立版 `1.1.0`（当前随包 `Zizai-1`）** | `QPCAUS10`（**`Zizai-1` / `ModernLMv2-8M`**） | **`7,914,574` / `8,080,736 B`** | 在保持 `QPCAUS10` 零额外参数与推理耗时下，升级为 **`104.6 亿` 零重复多域 WSD + Muon 预训练 + `35.4M/48.3M` 异构双超级教师四阶段蒸馏 + 锁定 INT8 网格校准**，并联动重训 38 维 `VariantMLP` 与扩宽混拼/纠错解码召回；40,715 题盲测净增 **+487 题**（`confirm` 长句 **`70.87%`**、后半句 **`64.30%`**、总首选 **`55.33%`**，详见 [ZIZAI_1_TRAINING.md](ZIZAI_1_TRAINING.md)） |

下表保留 `1.0–1.1` 代际 6 层基础模型（`QPCAUS01`，`7,905,280` 参数）的八阶段训练归档记录（对应 [recipe8.py](solo/recipe8.py) 与 [training.json](weights/training.json)），供历史对照与复现参考。

| 阶段 | 输入与方法 | 进入下一阶段的结果 |
|---|---|---|
| `base` | LCCC-base 与 FineWeb-2 中文，共 39 个分片，聊天抽样概率 34% | 125,311 步，1,350,008,958 个目标位置，取末次检查点 |
| `extend8` | 追加 36 个分片。旧聊天、旧网页、新聊天、新网页的抽样概率依次为 13%、6%、12%、69% | 83,089 步，900,003,369 个目标位置 |
| `avg8` | 在开发集比较同一轨迹的多个检查点和插值 | 追加训练 5 亿至 9 亿位置每隔 1 亿取一次，五份权重各占 20% |
| `fit8` | `p01` 至 `p12` 共 10,496,050 组真实候选，含短语与跨词边界片段 | 第 27,340 步 |
| `join8` | `p13` 共 460,800 组，含双词组合及连续片段 | 共跑 1,200 步，取第 200 步，累计 76,800 组。这是评测里的字在旧版 |
| `refine8a` | 换序重放 `p01` 至 `p13`，降低学习率并约束漂移 | 28,540 步中取第 24,439 步，累计 9,382,434 组 |
| `edge8b` | 只更新分隔符的 256 个参数，聊天与网页各半 | 1,024 步中取第 512 步，524,288 条，标点后 4,386,214 个目标字 |
| `edge8f` | 全模型训练。标点损失权重 0.24，同步重放普通候选，`keep=0.12`、`kl=0.75` | 6,144 步中取第 3,072 步，1,572,864 条，标点后 13,225,088 个目标字，另有 1,179,422 组普通候选 |

前两阶段的 75 个分片过滤后共有 1,471,156,931 个汉字。分片内按长度分批，按来源重新采样，目标位置含句尾标志和重复曝光。表中的各阶段累计量不能相加当作独立语料规模。最终部署一份模型，无需多模型投票。

### 行为水印

字在有两种验证方式。两者都是版本识别的辅助信号，不能单独证明模型归属。继续训练或重新量化可能影响结果。

1. [提示词验证](solo/mark8.py)在早期版本中以 `edge8f` 为起点，训练一个提示字对应的 256 个参数。当前 `QPCAUS10` 校准前的权重来源见[摘要比对](#怎样确认这些记录属于哪份模型)。验证使用三组各 24 个候选、两组对照上文和 16 个普通用法。验证时要求指定上文中的目标领先至少 0.25 分，并检查对照。原始提示词和对照材料单独保存。
2. [全拼验证](solo/name8.py)使用三组通用[公开姓名示例](examples/name8.tsv)。每组 12 个同音候选，评分时上文为空，FP32 与原生 INT8 分别独立计算无上文分布，要求首选在没有提示词时领先至少 0.25 分。此步骤不增加模型参数。

应用附带按字序排列的同音候选及其无上文分数。导出时依据 INT8 量化权重计算全部候选的分数，打分过程不读取训练标签，缓存也不指定优胜项。应用匹配模型摘要并检查分差，完整拼音才使用这组分数。这样冷启动或排序队列繁忙时仍有默认候选。显式置顶、扩展词库和个人学习仍能改变结果。直接测试输入法可以验证组装效果。要单独检查模型，请使用下面的第一条命令。三组已训练的姓名不计入通用准确率。

```sh
PYTHONPATH=Training "$py" -m solo.name8 verify
PYTHONPATH=Training "$py" -m unittest solo.test_name8
```

如有原生 `replay` 工具，可给 `verify` 添加 `--runner` 和可执行文件路径。若有独立保存的 `mark8` 阶段权重，执行 `python -m solo.name8 fit --weights /path/to/mark8.safetensors --out build/direct-name8` 可复跑第二步。当前公开权重已经包含两步的更新。八个基础训练阶段、两步微调、前后文件摘要及缓存来源均见[训练清单](weights/training.json)。

### 训练数据和复现范围

- **补充来源**　八层模型的归档还记录了教育类网页、百科和中文指令与回答。原有随包声明未覆盖这三类来源。分发前需核对[使用范围与授权记录](CORPUS.md#来源与使用范围)，特别是教育类网页的商用条件。

- 聊天来自 [LCCC-base 与 LCCC-large](https://huggingface.co/datasets/silver/lccc)，保留[上游 MIT 声明](../Resources/Smart/LCCC-LICENSE)。网页来自 [FineWeb-2 的 cmn_Hani](https://huggingface.co/datasets/HuggingFaceFW/fineweb-2)，遵循 [ODC-BY 1.0](https://opendatacommons.org/licenses/by/1-0/)。输入法词库另见[词典声明](../Data/NOTICE.md)。
- 中文片段经过简体化、长度检查、噪声过滤、去重和留出数据排除。训练候选由字在公开词库生成。不同来源之间仍可能存在相似语料。除明确授权的公开姓名样本外，个人词库、用户输入、私有验证材料和第三方模型不随仓库分发。
- 仓库提供训练逻辑、抽样计划、最终 FP32 权重、可运行的 CPU 样例和 INT8 导出。原始语料、完整候选池、历史排除表、未公开留出题、训练中间状态与优化器不在仓库内。**可以逐字节重建应用权重，可以用新数据训练。仅凭一次克隆无法从零重放历史训练的全部批次。**

### 在 Mac 上检查完整研究工具

需要进一步整理数据或跑研究回归时，可在同一 Python 3.12 虚拟环境中补装研究依赖。运行这组测试不需要任何原始语料。

```sh
"$py" -m pip install -r Training/requirements-data8.txt
"$py" -m unittest -v solo.test_solo solo.test_context8 solo.test_train8
```

### 原始 CUDA 训练脚本

在项目根目录运行下列命令，只打印原训练路径的 8 条命令，不会启动训练。`--original-schedules` 使用归档的[首轮](weights/base-schedule.json)和[追加](weights/extend8-schedule.json)分片顺序和摘要。第一轮网页分片尚在传输，第一遍只使用了 16 份。使用自己准备的数据时省略该选项。

```sh
export PYTHONPATH=Training
"$py" -m solo.recipe8 --original-schedules
```

1. 数据整理见[历史语料流程](README.md)、[数据来源](CORPUS.md)和[独立模型数据准备](solo/README.md)。原始分片由 [preprocess.py](solo/preprocess.py) 与 [extension.py](solo/extension.py) 生成。普通候选用 [pack_rank.py](solo/pack_rank.py) 打包。`p11`、`p12`、`p13` 分别由 `short_train`、`sentence_train` 和 `join_train` 生成，再用 `import_short.py` 导入。只将训练分片和必要验证数据放到 GPU 机器。
2. 在已有上述资料的 Mac 工作区，以下步骤先保留评测数据，再构建标点训练分片。生成目录必须是新目录。`edge-dev.jsonl` 只用于选择检查点，`locked.jsonl` 不送入训练。

```sh
x=build/qp-train/solo
"$py" -m solo.holdout8 "$x/eval-fresh"
"$py" -m solo.holdout8 "$x/eval-fresh" --fixed
"$py" -m solo.boundary_data "$x/eval-fresh" "$x/eval-punct"
for source in chat web; do
  "$py" -m solo.boundary_data "$x/eval-fresh" "$x/eval-punct" \
    --source "$source" --dest "$x/edge/train" --count 4
done
"$py" -m solo.holdout8 "$x/eval-punct" --development "$x/edge/train/edge-dev.jsonl"
"$py" -m solo.overlap8 "$x/eval-fresh" "$x/eval-punct" "$x/edge/train" "$x/audit-8.json"
```

3. Linux 训练环境见 [CUDA 依赖版本](linux-cu130.lock)，在独立环境安装。训练工作区根目录需要 `vocab.json`、`valid.jsonl`、`dev.jsonl`、`strict-dev.jsonl`。`train/` 下放预训练及标点分片的 `.u16.gz`、同名 `.json` 和 `edge-dev.jsonl`。`rank/` 下放 `p01` 至 `p13` 对应的 `.npy` 和 `.json`。训练脚本会检查 GPU 0 和输入摘要。在仓库根目录用训练环境的 Python 执行，可用 `--start` 和 `--end` 限定阶段，已有上游检查点时才可从中间阶段开始。

```sh
python -m solo.recipe8 --execute /path/to/prepared-data --start base --end edge8f
```

4. 将自己训练得到的可信检查点放回含 `safetensors` 的环境，导出时配套使用同一份词表。以下命令假定字符 ID 与仓库一致。

```sh
"$py" -m solo.train8 pack /path/to/prepared-data/checkpoints/edge8f/best.pt build/export.safetensors
"$py" -m solo.native build/export.safetensors build/export8 --root Resources/Smart --bits 8
```

### 文件校验

```text
e4170dbf036511c91e70f3b0f4840e82f43d02b7a11ea3402c299b2056a11c9b  Training/weights/qingpin-8m.safetensors
74e2b56712383f8c7b961220f19a823e93b115ef26149ada6abd0b8387669f2b  Resources/Smart/lm.qpc
88af375c73616693524e5c7144dda493c1aff157c1e1feeef5ccc49830085289  Resources/Smart/vocab.json
7309de2a3679c1b912aa9f44ec56817dfb7aecb166133ecd14c52bfce7c5f4f9  Resources/Smart/variants.qpv
0b5ab80afa071004d25b73f014a83c5254880f0b1dfd5b1f0ee2c56280859f3f  Resources/Smart/model.json
fa218c205243efc322fcd04a521bf70a5163985ff8ce20e155319ebf6dc9d01d  Resources/name-scores.json
51319f77bd3dba6455c4972f62bb66bb904aec23a37e0dff45ed2fd4c5d4ee5d  Resources/pairs.qpl
796f797bb09e0853712727ad0d4946c9ebd11b5cd97a895ada761c57f7ff0c2f  Resources/short.qps
```
