# 轻拼 8M 中文候选排序模型

轻拼先把拼音切分并召回候选，再用这个模型给每个候选打分。例如，`bianyi` 在「病毒发生了」后应选「变异」，在「这段代码还没有」后应选「编译」。模型只看最近的中文上文与候选本身，无法补出候选池里缺少的答案。输入法还会参考手动置顶、学习记录和词频。

[同规模横向评测](solo/COMPARISON_8M.md) · [模型定义](solo/model.py) · [训练命令](solo/recipe8.py) · [训练数据署名](../Resources/Smart/NOTICE)

## 从已有模型开始

当前权重对应 `edge8f`。普通 Git 克隆即包含两份权重，无需 Git LFS。构建应用只需要 `Resources/Smart`，无需 Python 训练环境、网络模型服务或第三方推理库。

| 文件 | 字节数 | 用途 |
|---|---:|---|
| [qingpin-8m.safetensors](weights/qingpin-8m.safetensors) | 31,628,064 | 77 个 FP32 参数张量及词表摘要，可继续训练 |
| [lm.qpc](../Resources/Smart/lm.qpc) | 8,132,640 | macOS 应用内的 INT8 权重 |
| [vocab.json](../Resources/Smart/vocab.json) | 135,197 | 字符与整数 ID 的固定映射 |
| [model.json](../Resources/Smart/model.json) | 431 | 格式、规格和对应的 SHA-256 摘要 |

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

## 结构与打分

这是一个字级因果 Transformer，有 **7,905,280 个可训练参数**。6 层，每层宽度 256，4 个注意力头，前馈层宽度 1,024。采用前置层归一化、GELU、共享输入与输出嵌入、32 个可学习位置向量，超过第 32 个位置时沿用最后一个。词表包含 12,284 个汉字和 4 个控制符。上文取最近 20 个字符。

1. 预训练时预测下一个字。逐字交叉熵之外，加上 `0.04 × (logsumexp(logits) − 12)²`，让推理时可以只算候选中实际出现的字。
2. 对每个候选，按顺序算每个字在其上文和前缀条件下的分数，减常数 12 后取平均。排序训练对同组候选的得分乘以候选平均长度的 0.85 次方，再优化正确选项的交叉熵。生产训练还用微调前的轻拼模型约束分数漂移。
3. 标点训练用已有的 `<unk>` 表示一个分隔符，只对标点后的汉字计算语言模型损失。先单独训练分隔符向量，再混合普通候选训练，降低对无标点输入的影响。
4. 通过[原生导出器](solo/native.py)按输出通道对称量化，矩阵的整数范围为 −127 到 127。应用里[候选前缀树](../Sources/CandidateTree.hpp)复用上文和共同前缀，[原生推理](../Sources/NativeRanker.hpp)用 Accelerate 做 FP16 矩阵乘法，最终累计用 FP32。每次等待预算 6 毫秒，模型忙或超时会沿用已有候选。

## 已发布权重的训练过程

这次从随机参数训练轻拼 8M。早期目录还包含 Qwen、双向模型、16M、蒸馏和 INT4 对照实验。下表这条训练路径只用轻拼自己的 8M 权重及公开语料，未使用外部教师或水杉打分。

| 阶段 | 输入与方法 | 进入下一阶段的结果 |
|---|---|---|
| `base` | LCCC-base 与 FineWeb-2 中文，共 39 个分片，聊天抽样概率 34% | 125,311 步，1,350,008,958 个目标位置，取末次检查点 |
| `extend8` | 追加 36 个分片。旧聊天、旧网页、新聊天、新网页的抽样概率依次为 13%、6%、12%、69% | 83,089 步，900,003,369 个目标位置 |
| `avg8` | 在开发集比较同一轨迹的多个检查点和插值 | 追加训练 5 亿至 9 亿位置每隔 1 亿取一次，五份权重各占 20% |
| `fit8` | `p01` 至 `p12` 共 10,496,050 组真实候选，含短语与跨词边界片段 | 第 27,340 步 |
| `join8` | `p13` 共 460,800 组，含双词组合及连续片段 | 共跑 1,200 步，取第 200 步，累计 76,800 组。这是评测里的轻拼旧版 |
| `refine8a` | 换序重放 `p01` 至 `p13`，降低学习率并约束漂移 | 28,540 步中取第 24,439 步，累计 9,382,434 组 |
| `edge8b` | 只更新分隔符的 256 个参数，聊天与网页各半 | 1,024 步中取第 512 步，524,288 条，标点后 4,386,214 个目标字 |
| `edge8f` | 全模型训练。标点损失权重 0.24，同步重放普通候选，`keep=0.12`、`kl=0.75` | 6,144 步中取第 3,072 步，1,572,864 条，标点后 13,225,088 个目标字，另有 1,179,422 组普通候选 |

前两阶段的 75 个分片过滤后共有 1,471,156,931 个汉字。分片内按长度分批，按来源重新采样，目标位置含句尾标志和重复曝光。表中的各阶段累计量不能相加当作独立语料规模。最终部署一份模型，无需多模型投票。

### 训练数据和复现范围

- 聊天来自 [LCCC-base 与 LCCC-large](https://huggingface.co/datasets/silver/lccc)，保留[上游 MIT 声明](../Resources/Smart/LCCC-LICENSE)。网页来自 [FineWeb-2 的 cmn_Hani](https://huggingface.co/datasets/HuggingFaceFW/fineweb-2)，遵循 [ODC-BY 1.0](https://opendatacommons.org/licenses/by/1-0/)。输入法词库另见[词典声明](../Data/NOTICE.md)。
- 中文片段经过简体化、长度检查、噪声过滤、去重和留出数据排除。训练候选由轻拼公开词库生成。不同来源之间仍可能存在相似语料。早期实验的私人姓名种子、个人词库、用户输入和第三方模型不随仓库分发。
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
434bfd88125588493e52c861287b841ba74a2d3ca15c78a09577769309c5d6c0  Training/weights/qingpin-8m.safetensors
8fd2fd680e437718a064cf89774e87eb00e872b3ecf75578e72214a8638ccc9b  Resources/Smart/lm.qpc
88af375c73616693524e5c7144dda493c1aff157c1e1feeef5ccc49830085289  Resources/Smart/vocab.json
```
