# 字在 8M 中文候选排序模型

字在先把拼音切分并召回候选，再用这个模型给每个候选打分。例如，`bianyi` 在「病毒发生了」后应选「变异」，在「这段代码还没有」后应选「编译」。模型只看最近的中文上文与候选本身。应用还会用汉字搭配表补充候选，参考手动置顶、学习记录和词频。

[通俗演进全记录](MODEL_HISTORY.md) · [训练与协同教训](TRAINING_LESSONS.md) · [新一代 8M 架构与缩放律](MODERN_8M.md) · [同规模横向评测](solo/COMPARISON_8M.md) · [模型定义](solo/modern_model.py) · [历史训练命令](solo/recipe8.py) · [训练数据署名](../Resources/Smart/NOTICE)

## 从已有模型开始

当前随包发布权重为新一代 **`ModernLMv2-8M`**（原生二进制格式 `QPCAUS10`，经 12B 语料 `15.98M` 大教师跨尺度蒸馏，导出前加入了[行为水印](#行为水印)与无上文姓名校准）。普通 Git 克隆即包含 FP32 与 INT8 两份权重，无需 Git LFS。默认构建使用 `Resources/Smart`、`Resources/pairs.qpl`、`Resources/name-scores.json` 和独立的[短词索引](solo/SHORT_WORDS.md)，无需 Python 训练环境、网络模型服务或第三方推理库。

| 文件 | 字节数 | 用途 |
|---|---:|---|
| [qingpin-8m.safetensors](weights/qingpin-8m.safetensors) | 31,665,848 | 83 个 FP32 参数张量（`7,914,574` 参数）及词表摘要，可继续训练 |
| [lm.qpc](../Resources/Smart/lm.qpc) | 8,080,736 | 应用内的 `QPCAUS10` Full-INT8 量化权重（macOS 与 iOS 共享） |
| [vocab.json](../Resources/Smart/vocab.json) | 135,197 | 12,288 个字符与整数 ID 的固定映射 |
| [model.json](../Resources/Smart/model.json) | 544 | 格式、规格、上下文窗口（32 字）和对应的 SHA-256 摘要 |
| [variants.qpv](../Resources/Smart/variants.qpv) | 120,657 | `QPRDG001` 零参数合法音节与汉字读音索引（绑定当前模型与词表摘要） |
| [name-scores.json](../Resources/name-scores.json) | 1,185 | 同一份 INT8 模型计算的无上文姓名分数，供冷启动时使用 |
| [pairs.qpl](../Resources/pairs.qpl) | 992,940 | 288,992 对常见相邻汉字的量化代价，供全拼组词使用 |
| [short.qps](../Resources/short.qps) | 2,184,652 | 独立生成的 157,425 条二至四字词读音，包含全拼和混拼排序数据 |

在仓库根目录使用 Python 3.12。下面的测试只需要 CPU，使用临时目录，不会覆盖内置模型或安装输入法。

```sh
python3.12 -m venv build/train8-venv
py=build/train8-venv/bin/python
"$py" -m pip install -r Training/requirements-8m.txt
export PYTHONPATH=Training
"$py" -m solo.train8 verify
"$py" -m unittest -v solo.test_train8
"$py" -m solo.train8 score --context 病毒发生了 编译 变异
"$py" -m solo.train8 score --context 这段代码还没有 变异 编译
```

`verify` 会核对[训练清单](weights/training.json)、分片计划摘要、FP32 文件与字表，重新量化并逐字节比对五个应用资源文件。`score` 打印每个候选的平均分，分数越高越靠前，前两例的第一名应分别是「变异」和「编译」。这是模型单独排序的结果。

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
- 默认从公开权重出发，用全新的 AdamW 优化器。使用 `--weights build/demo8/model.safetensors` 接着训练，或使用 `--random-init` 从随机参数起步。可选 `--device cuda`、`--seed`、`--lr`。每次指定新的 `--out` 目录。
- 输出包含 `model.safetensors`、`Smart/` 和记录参数与摘要的 `run.json`。应先保留一批与训练文档、拼音分离的文本，比较新旧效果再部署。小样本微调可能让其他场景退步。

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

## 结构与打分

当前随包模型为 **`ModernLMv2-8M`**（定义见 [modern_model.py](solo/modern_model.py)，基础缩放律分析见 [MODERN_8M.md](MODERN_8M.md)）：一个带首层 Value 残差（`v0_logit`）、逐头输出门控（`head_gate`）与正字法字符直通残差（`emb_skip`）的现代字级因果 Transformer，共 **7,914,574 个可训练参数**。8 层，隐藏宽度 256，分组查询注意力 GQA（8 个查询头、2 个键值头，每头维度 32），融合 SwiGLU 前馈层（中间宽度 560）。采用前置 RMSNorm 与逐头 QK-RMSNorm、共享输入与输出字符嵌入、半切分旋转位置编码 RoPE（最大位置 64）。训练阶段联合多步前瞻预测头（MTP `t+2`，导出时无损剥离）并经 12B 语料 `15.98M` 大教师模型候选树跨尺度蒸馏。词表包含 12,284 个汉字和 4 个控制符（`<pad>`、`<unk>`、`<bos>`、`<eos>`）。运行时中文上文窗口为最近 **32 个字符**（总 KV 缓存比早期 6 层 GPT-2 缩小 33%）。

1. **自归一化语言建模**：预训练在预测下一字与 `<eos>` 的交叉熵之外，加入 `0.04 × (logsumexp(logits) − 12)²`，使推理阶段无需计算 12,288 全词表 Softmax，仅对候选树上实际出现的字与 `<eos>` 做稀疏点积即可跨候选直接比较。
2. **双轨 `<eos>` 完整性打分**：对完整词句候选同时计算逐字累加分与句尾 `<eos>` 完结分 `(char_sum + 0.30 × eos_val) / (L + 0.30)`，有效抑制简混拼与整句末尾的未完结虚词残片；训练时仅对语义完整的短语/分句监督 `<eos>` 头（见 [fit_modern8.py](solo/fit_modern8.py)）。
3. **跨尺度教师蒸馏与量化感知精调**：预训练与微调中复用 `<unk>` 作为分句标点分隔符，配合 RoPE 学习最长 48 tokens 的跨分句上下文；高歧义难例阶段融合 `15.98M` 大教师候选树 `<eos>`/逐字暗知识蒸馏与直通估计器 INT8 量化感知训练（见 [preference_qat8.py](solo/preference_qat8.py)）。
4. **原生 Full-INT8 与 SIMD 推理**：通过[原生导出器](solo/native.py)导出为 `QPCAUS10` 按输出通道对称 INT8 权重（亦兼容 `QPCAUS09` 分组 INT4 与 `QPCAUS06`）。应用内[候选前缀树](../Sources/CandidateTree.hpp)共享上文和公共前缀，[原生推理](../Sources/NativeRanker.hpp)直接以 INT8 访存字符嵌入（省去 6.0 MiB FP16 常驻展开），调用 Apple Silicon Accelerate 做 FP16 矩阵乘法与 16 路 ARM64 SIMD SwiGLU 激活。主线程同步等待预算为 6 毫秒，Apple M2 实测全按键中位响应耗时约 `0.77 ms`。

## 已发布权重的训练过程与版本演进

字在随包 8M 模型历经三代二进制架构演进（完整十二代痛点与评测对比见 **[MODEL_HISTORY.md](MODEL_HISTORY.md)**，`ModernLMv2-8M` 试错与解码器协同总结见 **[TRAINING_LESSONS.md](TRAINING_LESSONS.md)**，基础四阶段训练与 12 组缩放律定量分析见 **[MODERN_8M.md](MODERN_8M.md)**）：

| 代际与版本 | 格式标识 | 参数量 / INT8 体积 | 核心结构与训练升级 |
|---|---|---:|---|
| **`0.9.0 – 1.1.0`** | `QPCAUS01` | `7,905,280` / `8,132,640 B` | 6 层 MHA（20 字上文，GELU，Pre-LayerNorm）；`0.9.3` 统一单模型纠错，`1.0` 引入 `<eos>` 完结头，`1.1` 加入正字法最小对立训练 |
| **`1.2.0 – 1.3.1`** | `QPCAUS06`（`ModernLM-8M`） | `7,914,240` / `8,079,392 B` | 8 层 GQA 8/2（32 字上文，半切分 RoPE，RMSNorm + QK-Norm，SwiGLU `ff=560`），46% 书面语多域预训练 + 五轮难例 QAT + Model Soup；`1.3` 实现 INT8 字表直读与 macOS/iOS 双端（含九宫格）共享 |
| **实验对照（未发版）** | `QPCAUS09`（`ModernLMv2-10M`） | `9,984,334` / `6,887,616 B` | `Net2WiderNet` 扩宽至 `ff=896` + 主干分组 INT4 量化；实测 4-bit 舍入噪声会抹平全拼同音词 `0.1～0.3 nat` 细微序关系，未作为默认发布模型 |
| **`1.4.0`（当前随包版本）** | `QPCAUS10`（**`ModernLMv2-8M`**） | **`7,914,574` / `8,080,736 B`** | 回归 Full-INT8，新增 `+334` 参数（首层 Value 残差 `v0_logit`、逐头门控 `head_gate`、字表直通 `emb_skip`）及训练期 `t+2` MTP 辅助头（导出剥离）；经精调 `16M` 双粒度蒸馏与 `<bos>` 后半句特权蒸馏，配合神经词格同步束搜索与双模态二元防误纠，40,715 题 26 项全量零退步（长句 `68.3%`，中位按键 `0.86 ms`） |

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

1. [提示词验证](solo/mark8.py)在 `edge8f` 上训练一个提示字对应的 256 个参数，使用三组各 24 个候选、两组对照上文和 16 个普通用法。验证时要求指定上文中的目标领先至少 0.25 分，并检查对照。原始提示词和对照材料单独保存。
2. [全拼验证](solo/name8.py)使用三组通用[公开姓名示例](examples/name8.tsv)。每组 12 个同音候选，评分时上文为空，FP32 与原生 INT8 分别独立计算无上文分布，要求首选在没有提示词时领先至少 0.25 分。此步骤不增加模型参数。

应用附带按字序排列的同音候选及其无上文分数。导出时依据 INT8 量化权重计算全部候选的分数，打分过程不读取训练标签，缓存也不指定优胜项。应用匹配模型摘要并检查分差，完整拼音才使用这组分数。这样冷启动或排序队列繁忙时仍有默认候选。显式置顶、扩展词库和个人学习仍能改变结果。直接测试输入法可以验证组装效果。要单独检查模型，请使用下面的第一条命令。三组已训练的姓名不计入通用准确率。

```sh
PYTHONPATH=Training "$py" -m solo.name8 verify
PYTHONPATH=Training "$py" -m unittest solo.test_name8
```

如有原生 `replay` 工具，可给 `verify` 添加 `--runner` 和可执行文件路径。若有独立保存的 `mark8` 阶段权重，执行 `python -m solo.name8 fit --weights /path/to/mark8.safetensors --out build/direct-name8` 可复跑第二步。当前公开权重已经包含两步的更新。八个基础训练阶段、两步微调、前后文件摘要及缓存来源均见[训练清单](weights/training.json)。

### 训练数据和复现范围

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
474f81c18147f0cb5dcbfdb6a33dad176f8b6792ffef08ffcefb581a6b47300a  Training/weights/qingpin-8m.safetensors
dedab22c6469ad631819a8143fd6a2f3c20f7b78d0b61cf43af135b2e595b83d  Resources/Smart/lm.qpc
88af375c73616693524e5c7144dda493c1aff157c1e1feeef5ccc49830085289  Resources/Smart/vocab.json
2fd040c01e35301a9f6bdefe716a7a2fe23697bc35d0d985aab0a1f21d1001fe  Resources/Smart/variants.qpv
c39bc35c2c17a274d1a1374201a2cc56d3d302032fcb1012c06ebe9748e2f365  Resources/Smart/model.json
7580321296601c5ac11eefa63fafef1d4b52a6aa08165f2a23ac25b1dba5f5b6  Resources/name-scores.json
51319f77bd3dba6455c4972f62bb66bb904aec23a37e0dff45ed2fd4c5d4ee5d  Resources/pairs.qpl
796f797bb09e0853712727ad0d4946c9ebd11b5cd97a895ada761c57f7ff0c2f  Resources/short.qps
```
