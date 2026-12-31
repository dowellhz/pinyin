# 早期独立排序模型与尺寸对照

> 这份记录讨论早期 6 层字在模型。当前应用的 `QPCAUS10` 使用 8 层、32 字上文。要验证仓库中的 FP32 权重、运行教学实验或复测当前候选，请从[模型指南](../MODEL.md)开始。

[同规模 8M 横向评测](COMPARISON_8M.md)比较了当时的字在和水杉的两个公开版本。此前的 [8M 与 16M 实验](RESULTS.md)包含 120,277 条留出题、两轮连续按键回放和包内权重核对，分别列出了打分延迟、逐键延迟和内存占用。

这组实验的输入是最近至多 20 个字符以及字在召回的候选。输出是每个候选的平均逐字分数。拼音切分、组词、纠错和本机学习仍由字在处理。没有出现在候选里的正确答案，单靠重排无法找回。模型从随机权重开始，训练、导出和原生运行都无需水杉权重、词表或打分。

应用默认只打包 [Resources/Smart](../../Resources/Smart) 中的一份 8M INT8 导出。当前版本的 [FP32 权重](../weights/qingpin-8m.safetensors) 可直接续训，完整阶段和导出方法见[训练指南](../MODEL.md)。随附的 [NOTICE](NOTICE) 说明训练数据来源。原始语料、中间训练检查点、留出题原文和对照模型保存在研究目录。下文记录包含旧版 `join8` 在内的尺寸对照实验。

## 两个尺寸

| 配置 | 8M | 16M |
|---|---:|---:|
| 可学习参数 | 7,905,280 | 15,981,312 |
| 层数 | 6 | 6 |
| 隐藏宽度 | 256 | 384 |
| 注意力头数 | 4 | 6 |
| 前馈层宽度 | 1,024 | 1,664 |
| 共享字符词表 | 12,288 | 12,288 |

两种模型都使用带因果掩码的 Transformer、共享输入输出嵌入、前置层归一化和 GELU。预训练预测下一个字符，目标函数包括交叉熵和自归一化惩罚。运行时只对实际需要的字做点积。共享上文与候选公共前缀只计算一次，每条路径只能读取自己的祖先节点。

原生文件有两种格式。INT8 每个输出通道有一个缩放因子。INT4 每 64 个权重共享一个半精度缩放因子，量化值的范围是 −8 到 7。导出时逐组最小化权重舍入误差。INT4 还可以固定整数码，在训练分片上微调缩放因子、归一化和偏置，用原来的全精度字在模型提供参考分数。

字符嵌入常驻时保持压缩。六层投影共用一层大小的 FP16 缓冲区，8M 约 1.5 MiB，16M 约 3.56 MiB。串行排序队列做矩阵运算，同时最多允许一个辅助任务展开下一步的权重。辅助任务只写空闲区域。每次交换前等待它结束，异常退出时也会等待。投影使用半精度缩放因子和 macOS Accelerate 做 FP16 矩阵运算，注意力归一化和最终累计用 FP32。原生版不带 ONNX Runtime。另提供 ONNX 浮点和动态 INT8 导出，以便区分模型容量、量化和运行时的影响。权重文件字节数、进程内存增量和整个应用体积分别测量。

## 训练数据与防泄漏

输入依赖前几轮构建的固定词库、候选池和公开语料，见 [训练说明](../README.md) 与 [数据来源](../CORPUS.md)。本轮使用完整 FineWeb-2 中文 Parquet 文件的训练区段和 LCCC-base 训练文件的前 640 万条对话。保留长度 4 到 32 的中文片段，过滤广告、明显的个人信息提示、私人姓名与已保留的评测内容。每个来源分别用指纹去重。指纹冲突会丢弃部分片段。

- 39 个分片包含 72,973,513 个片段和 770,445,824 个汉字。聊天 130,445,618 字，网页 640,000,206 字。训练时提高聊天采样权重，训练步数中的预测位置含句尾标志。
- 候选训练从已有一千万行数据中抽取 9,382,434 行。只保留普通聊天与网页来源，去除私人姓名种子、人工模板和超长候选。
- 补充 502,305 组没有上文的短句训练样本。它们来自预训练文本，经字在查询候选，排除已保留的完整拼音。三、四字短语诊断集仅用于查错，不计入正式结果。
- 追加 36 个分片，含 640,000,189 个网页汉字和 60,710,918 个聊天汉字。两轮共 1,471,156,931 字。训练时按来源抽样并重复部分数据，实际预测位置数量另计。
- 额外 611,311 组候选取自追加语料。让原生引擎只查词和分词，取跨词边界的候选，剔除保留拼音和固定回归题。其中 338,272 组是截短的句子，273,039 组是完整片段。12 个候选分片合计 10,496,050 组，单轮 27,340 批，每批最多 384 组。
- 通用留出集含 30,000 个新文档，每个文档一题，聊天与网页各半。候选召回失败照常计错。允许以前遇到过同样的拼音。
- 严格留出集另有 30,000 题。排除旧候选训练中出现的完整拼音、已使用文档和完整文本，还排除预训练片段的任何匹配子串。每个目标拼音只出现一次。这会偏向较少见、较长的输入。
- 同音词留出集有 60,277 题，要求至少两种真实出现过的双字词进入候选。它专门测消歧，命中率不宜与通用集直接比较。
- 旧验证集、严格验证集、同音词验证集分别有 68,317、10,000 和 20,298 题。模型选择只看验证数据。新留出集在选择权重、运行时和主要对比之后使用。

## 复现

在仓库根目录设置环境。以下使用的旧数据文件在 `build/qp-train`，先完成上轮数据构建和 `Training/ambiguity` 的保留集准备。Mac 端 Python 环境要求 3.12，使用 PyTorch、NumPy、pyarrow、pypinyin、OpenCC、xxhash、pyahocorasick、onnx 和 onnxruntime。

```sh
export PYTHONPATH=Training
d=build/qp-train
x=$d/solo
py=$d/venv/bin/python
mkdir -p "$x"
"$py" -m solo.data
"$py" -m solo.vocab
"$py" -m solo.preprocess chat 7
"$py" -m solo.preprocess web 32
"$py" -m solo.strict
"$py" -m unittest solo.test_solo
```

数据生成程序保护已封存的文件，复现时使用新的工作目录。将 `train`、`vocab.json`、`strict-dev.jsonl`、旧验证数据 `valid.jsonl` 和同音词验证数据 `dev.jsonl` 放到 Linux 工作区。训练脚本放入其子目录 `run`，十个带清单的候选训练分片放在工作区上一级。CUDA 环境见 [锁定版本](../linux-cu130.lock)。GPU 训练开始前会检查空闲状态，不结束其他任务。

```sh
python run/pack_rank.py 1 2 3 4 5 6 7 8 9 10
python run/train_lm.py --train --run base --max-web 34
python run/schedule.py checkpoints/base
python run/train_lm.py --train --run wide --size 16m --max-web 34 --schedule checkpoints/base/schedule.json
```

首轮运行期间部分网页分片仍在传输，第一轮网页只读取了 16 个分片。要逐批复现这次训练，请为两个尺寸都传入归档的 `--schedule` 文件。预训练预算、随机种子、批次顺序、学习率和验证时间点相同。将两个目录的 `schedule.json` 和 `valid.jsonl` 取回 Mac，运行 `python -m solo.audit` 检查输入清单和每次验证的累计曝光量。设备和软件版本会影响舍入结果。

## 追加语料与任务微调

在 Mac 上将 [LCCC-large 训练文件](https://huggingface.co/datasets/silver/lccc) 保存为 `$d/sources/chat-large.gz`，校验值见 extension.py。追加的 [FineWeb-2](https://huggingface.co/datasets/HuggingFaceFW/fineweb-2) 中文分片由 fetch_extension.py 按固定版本、长度和 SHA-256 获取。训练数据只从新对话和不同网页切片中提取。过滤时剔除 LCCC-base 整段重复对话，按初始 39 个分片预填位图并在各来源内去重。位图有误丢弃的可能，不保证不同来源之间完全无重复。保留正常界面用语，继续排除诱导关注、下载等推广文本。

```sh
"$py" -m solo.short_dev
"$py" -m solo.short_train
"$py" -m solo.fetch_extension
"$py" -m solo.extension prepare
"$py" -m solo.extension talk
"$py" -m solo.extension more --max 32
"$py" -m solo.leakage
bash Training/solo/engine.sh
"$py" -m solo.sentence_train
"$py" -m solo.leakage --add-sentences
```

将 `extra/train` 的文件放入 Linux 训练区的 `train`，并将 `rank` 里 `p11` 和 `p12` 对应的 `.npy.gz` 和 `.meta.json` 文件放到 `rank`。从两个尺寸的预训练末次检查点开始，保持继续训练的总曝光量和学习率相同。结束后在 Mac 上使用 `python -m solo.audit --extend` 核对。原始资料和检查点只保存在研究工作区内。

```sh
python run/import_short.py rank
python run/import_short.py rank --part p12
python run/train_lm.py --train --run extend8 --size 8m --extend checkpoints/base/lm-1350m.pt --seed 624001 --budget 900000000 --every 100000000 --lr 0.00022 --warmup 10000000
python run/train_lm.py --train --run extend16 --size 16m --extend checkpoints/wide/lm-1350m.pt --seed 624001 --budget 900000000 --every 100000000 --lr 0.00022 --warmup 10000000 --schedule checkpoints/extend8/schedule.json
```

`average.py` 对相同训练轨迹的模型比较原始、追加、三个中间比例和追加训练末五次的参数平均。导出时始终是单个模型。`fit.py` 按候选组优化正确词的排序，使用同一模型微调前的分数约束漂移。每组只提供真实上文和候选字，不把正确位置、原始词频顺序或数据集标识编码进特征。按普通、同音和严格验证集命中率等权平均选择微调检查点。没有进步时保留原模型。

```sh
for size in 8 16; do
    python run/average.py --train --run "avg$size" --size "${size}m"
    python run/fit.py --train --run "fit$size" --source "checkpoints/avg$size/best.pt" \
        --shards 12 11 1 2 3 4 5 6 7 8 9 10 --steps 27340
done
```

训练时对每个分片经打乱、按长度分组后的全部样本索引和批大小计算 SHA-256，保存顺序指纹。取回 `rank/p01.json` 到 `rank/p12.json`、两份 `summary.json` 和两个初始模型后，运行 `python -m solo.audit --ranking`。它校验分片来源、顺序指纹、训练步数和总行数。两个模型在不同步数上的最佳权重可能不同。

用 `--teacher` 可选取本轮较宽的字在模型做训练教师，要求字表完全相同。蒸馏后的部署文件只含学生参数。`calibrate.py` 只在训练分片上校准 INT4。默认保持整数码固定，`--code-lr` 设为正数时可以通过直通估计更新整数码。导出两者时均须使用 `--bits 4`。

为检查没有明显词界的短标题，另用 `python -m solo.join_train` 在 Mac 上构建可选分片 p13。包含 153,600 组从公开词库随机取出的双词组合和 307,200 组从自然语料中抽取的连续片段。它们经相同的字在引擎生成候选，并排除留出题与固定回归题。另有一万组未用于这一轮训练的随机组合，只用于检查切分。随机组合有时不符合语义，不能用它的正确率估计日常输入表现。p13 单独实验，不计入两种尺寸的主训练。

```sh
python run/fit.py --train --run teach8 --source checkpoints/avg8/best.pt \
  --teacher checkpoints/fit16/best.pt --temperature 1.5 --keep .08 --kl .8 \
  --shards 12 11 1 2 3 4 5 6 7 8 9 10 --steps 27340
# 将 p13 的压缩文件和元数据放到训练机的 rank 目录后再执行
python run/import_short.py rank --part p13
python run/fit.py --train --run join8 --source checkpoints/fit8/best.pt \
  --shards 13 --steps 1200 --separate --lr 1.5e-5 --warmup 80 --keep .1 --kl .3
python run/calibrate.py --train --run cal16 --source checkpoints/fit16/best.pt \
  --shards 12 11 1 2 3 4 --steps 8000
```

`--separate` 保留新增阶段中验证得分最好的检查点，即使它不及原模型。未改动的原模型保留为对照。另用同一组候选训练参数加 `--lm .12 --separate`，比较同时预测正确词中每个汉字的影响。对比两种尺寸时从各自的 avg 检查点开始。INT4 直通估计实验在校准命令中加 `--code-lr .000008`，从全精度检查点重新校准。另保留两个 8M 切分实验的末次检查点用于与提前停止的 INT4 比较。要比较采用和放弃某种训练方法的效果，还要检查自然输入与整句回归。

独立的标注消融实验从训练集选取易混词，按原标注、仅软化置信度、复核后的方向与置信度分三组。每种用三个相同种子重复。第一批选例用过参考模型，第二批仅用字在早期检查点选例。它们只用于验证标注方法，不参与独立预训练或正式测试。

## 本机验证

首次克隆可直接按[公开权重的无界面测试](../MODEL.md#手动量化与构建)运行。以下历史对照示例把检查点导出到私有目录，直接测试与输入法相同的原生实现，无需切换系统输入源或取得窗口焦点。涉及水杉或 ORT 的对照工具需先按[公开测试步骤](COMPARISON_8M.md#复跑公开测试)准备 `build/smart` 下的参考权重和运行库。

```sh
bash Training/solo/compile.sh
bash Training/solo/typing.sh
bash Training/solo/engine.sh
"$py" -m solo.native "$x/checkpoints/base/best.pt" "$x/models/lm8"
"$py" -m solo.native "$x/checkpoints/wide/best.pt" "$x/models/lm16"
"$py" -m solo.native "$x/checkpoints/wide/best.pt" "$x/models/lm16q4" --bits 4
"$py" -m solo.parity "$x/models/lm8" "$x/checkpoints/base/best.pt"
"$py" -m solo.measure comparison ms eight="$x/models/lm8" sixteen="$x/models/lm16" --memory --sets mixed strict-dev hom-dev valid
```

`parity` 将批量树形推理与单独计算每个词的 PyTorch 结果对齐，并验证乱序和损坏文件。对拟采用的导出目录执行 `bash Training/solo/check.sh 目录`。脚本在独立目录编译真实引擎，测试长句、简拼、姓名、个性化、客户端隔离与超时回退。默认安装与已签名程序不会被改写。

`sentences`、`compounds` 和 `pairs` 是用于检查实际候选展示的开发工具。第一项可以测试固定回归题与整句。第二项从聊天、网页各 25 万个自然片段中选择末字可能与词库切分冲突的输入，按文档拆成探索与复核两组。第三项按文档抽取聊天、网页各 2 万个标点分隔的双字片段，另附移除上文后的双字诊断。双字诊断与词组复核都允许常见词重复，不能作为正式测试的替代。运行时需保留改动前的命令行程序，以便在同一词库和模型上比较。

`measure` 的模型参数只接收上下文和候选，程序不会传给模型正确答案。各模型在同一进程对同一题轮换先后次序，预热后只计至少两个候选的打分耗时。内存增量使用独立进程重复三次取中位数。统计文件同时列出配对命中差、按拼音聚类的区间、正确首选误降、第二项提升及按 6 毫秒回退模拟的命中数。它衡量的是候选重排，整机输入还包含词库查询和应用事件的耗时。

`keystrokes` 另测实际逐键输入。在聊天与网页各抽 1,000 个有上文的词和 1,000 个完整句子，按文档标识的散列选样，四组文档互斥。测试用原版 Session 连续输入每个字母，启用默认查词、纠错、后台队列和真实 6 毫秒超时。键间不人为停顿，记录候选首页和超时后的实际首选。排除个性化学习、宿主应用和窗口绘制。繁忙跳过、真实超时、整个按键超过 6 毫秒是不同的统计。

在含 `valid`、`strict-dev`、`hom-dev` 的同一次完整验证中，按三类首选命中率的等权平均选模型。先排除应用测试未过或超过普通验证延迟上限的方案。平均命中率落后不超过 0.05 个百分点时优先低内存。用 `python -m solo.choose 验证目录 --models 验证时的模型参数 --passed 通过测试的模型名 --record` 保存一次选择记录。程序会核对原生模型与检查点、验证曲线、教师和数据分片的对应关系。需要取回所用检查点的原始目录结构、摘要与校验文件。

使用 `measure --freeze 模型名 --sets general strict hom` 将主对比、模型、评测文件、训练检查、运行库与计时程序绑定。确认模型选择和文件一致后才打开测试集打分。再在同一目录运行 `keystrokes --final` 和 `python -m solo.verdict 结果目录名` 独立汇总逐行结果。逐键记录只含排名、耗时和队列计数。通过条件是通用集上逐题配对和按拼音聚类的 95% 置信区间下界都大于零，且打分 P95 不超过参考模型的 1.10 倍及 6 毫秒。严格集、同音集、逐键输入和其他模型之间的对比均为补充分析。

使用 `ms`、`eight`、`sixteen`、`four`、`tiny` 分别表示水杉、8M INT8、16M INT8、16M INT4 和 8M INT4。用 `hybrid` 追加原辅助排序器作对照。六种方案逐键回放时轮换次序，每种都各有一次最先运行和最后运行。正式回放必须包含冻结时的所有方案。最后在命令 `python -m solo.report 结果目录名` 后追加冻结时的模型参数，生成仅包含汇总数据的离线网页。程序会重新校验逐题分数和逐键明细。保留每组的系统负载采样用于解释波动，不按负载过滤任何题目。

在**新的实验目录**中，先按下列命令做开发集验证。示例给出四种规格的导出路径。先核对每种规格对应的模型，再执行 `--record`。记录过程中会重跑标记为通过的应用测试，任何一项失败都会中止。正式评分前将实验约定写入私有目录中的 `selection.md`。封存的评测不会自动重选或覆盖记录。

```bash
models=(ms "eight=$x/models/join8" "sixteen=$x/models/fit16" "four=$x/models/ste16" "tiny=$x/models/avg8-q4")
"$py" -m solo.measure best-dev "${models[@]}" --memory --sets valid strict-dev hom-dev
"$py" -m solo.choose best-dev --models "${models[@]}" --passed eight sixteen four tiny --record
primary=$("$py" -c 'from solo.measure import read,ROOT; print(read(ROOT/"selection.json")["primary"])')
"$py" -m solo.measure final "${models[@]}" hybrid --freeze "$primary" --memory --sets general strict hom
"$py" -m solo.keystrokes final "${models[@]}" hybrid --final
"$py" -m solo.report final "${models[@]}" hybrid
```

使用 `./build.sh --independent-model 模型目录` 在单独的临时目录里构建原生应用，使用本地临时签名。再用 `bash Training/solo/verify_app.sh 新构建的应用路径` 校验签名，并用该应用的词库、权重和编译对象执行无界面测试。两条命令都不会安装、切换输入源或发布版本。

## 复测与退出

`compile.sh` 和 `typing.sh` 接受一个可选的输出目录。默认目录已有 `final/frozen.json` 时，脚本会停止，防止重编译破坏原始实验的校验值。调试请传入新目录。正式实验仍需使用与清单一致的程序、词库、运行库和权重。

正常按键最多等待后台排序 6 毫秒。切换设置和空闲卸载会异步释放模型。退出应用或结束逐键回放时，主线程调用 `shutdown` 等待排序队列清理结束，以免 ONNX 的全局析构与模型释放同时执行。回放计时在清理前结束。测试覆盖超时、队列繁忙、关闭后立即退出、预热中退出和重复退出。

如回放进程中断，保留原始清单、失败日志和已完成的固定候选记录。若修改了可执行文件，请在另一份清单注明原清单哈希、代码差异和新程序哈希，从头回放各方案。保留所有完整轮次的结果。相同样本的耗时复测只能用于观察运行波动。
