# 轻拼模型训练

**当前源码请从[轻拼 8M 训练指南](MODEL.md)开始**。内有可直接加载的 FP32 权重、CPU 续训示例、完整 GPU 训练阶段和 INT8 导出方法。另见[同规模横向对比](solo/COMPARISON_8M.md)和[独立模型实验记录](solo/README.md)。

## 历史实验与数据准备

下文保留早期双向模型、数据构建和辅助排序实验，供复现对照。早期实验模型有 15,931,072 个参数，7 层双向 Transformer，宽度 384，6 个注意力头。输入为最多 23 字上文、分隔符和最多 24 字的候选。模型给每条候选一个分数，再用同次输入的候选一起计算交叉熵。模型不直接读取拼音，也不生成文字。没有召回的答案需要改进引擎。

## 在 Mac 准备

使用 Python 3.12 和 Xcode 命令行工具。在项目根目录运行。脚本使用固定的 Tatoeba 快照，来源和署名规则见 [DATA.md](DATA.md)。如上游文件更新，先留存并核对新快照再更新散列。已有数据保存在本机忽略提交的 build/qp-train/data-v1。生成时使用新目录。

```sh
python3.12 -m venv build/qp-train/venv
py=build/qp-train/venv/bin/python
"$py" -m pip install pypinyin==0.55.0 opencc-python-reimplemented==0.1.7 torch==2.8.0 numpy==2.2.6
"$py" Training/prepare.py build/qp-train/cmn.tsv.bz2 build/qp-train/replay-v1 \
  --exclude build/regression/history/history.tsv --exclude build/regression/validation/validation.tsv
cp Training/DATA.md Data/{NOTICE.md,COPYING,THUOCL-LICENSE} build/qp-train/replay-v1/
"$py" Training/train.py --data build/qp-train/replay-v1
```

每句只抽一个片段，按无调拼音分组切分。相同规范化原句、相同片段拼音不可跨组。排除已登记的回归题原文、目标及拼音，其他私有题库可再传入 --exclude。候选来自公开词库和引擎，最多取八个完整匹配，排除拼写修复，不使用其他输入法答案。它是训练用候选池，与正式版的完整模型候选池有差异。

训练只用有正确答案且存在竞争项的样本。验证和测试保留没有召回的输入。验证统计总题数、召回、原引擎首选及模型首选。测试集只做完整性检查，不参与验证和参数选择。上下文为原句的前半段，不能代替实际对话评测。

## Linux 训练机

Python 3.12，依赖见 linux-cu130.lock。新机器在独立虚拟环境内用 pip install -r linux-cu130.lock 复现。训练目录下放入 ranker.py、train.py 和 data/v1 内的数据、清单、署名及许可文件。仅需 JSON、JSONL、TSV、文档与许可，无需复制 Mac 程序、个人词库或数据库。

默认命令隐藏所有 GPU，仅检查数据、合成张量的梯度、候选顺序和填充不变性、内存中权重保存与恢复。不会保存训练权重或启动后台任务。

```sh
CUDA_VISIBLE_DEVICES="" OMP_NUM_THREADS=2 .venv/bin/python -B train.py
```

仅在明确启动训练时才给 train.py 加 --train。脚本检查 GPU 0 的计算进程和空闲显存，有计算任务或可用显存不足 8 GiB 时退出，不操作其他服务。该检查只反映启动瞬间。默认两轮，按验证集记录结果，每轮保存权重和词表到新目录。检查点不含优化器状态。没有验证真实 GPU 训练、量化、延迟或正式版接入。目前不能将权重直接替换为客户端里的 lm_step.ort。

## 百万组语料 v2

从仓库根目录运行，使用 Python 3.12。依赖、来源和切分规则见上文和 [CORPUS.md](CORPUS.md)。本机完整复现实验还需要上一轮数据和两份历史排除表，它们不随代码分发。原始数据、生成数据和报告均写入 build/qp-train，默认不纳入版本控制。生成目录必须是新目录。

```sh
py=build/qp-train/venv/bin/python
"$py" -m pip install pyarrow==21.0.0
Training/fetch_corpus.sh
root=build/qp-train
out="$root/data-v2"
"$py" Training/corpus.py "$root/sources" "$out" --jobs 5 \
  --exclude build/regression/history/history.tsv \
  --exclude build/regression/validation/validation.tsv --previous "$root/data-v1"
"$py" Training/audit_corpus.py "$out" --previous "$root/data-v1" > "$out/audit.json"
cp Training/CORPUS.md Data/{NOTICE.md,COPYING,THUOCL-LICENSE} "$root/sources/LCCC-LICENSE" "$out/"
"$py" Training/train.py --data "$out"
```

下载工具仅取 LCCC-base 训练文件及固定的 FineWeb-2 中文 Parquet 数据范围与页脚。已有文件会重新核对摘要。训练集按行记录文件偏移，训练时仅打乱偏移并按批取样，避免常驻加载百万个字典。核查工具会重新运行部分训练拼音检查候选顺序，保留集只做完整性和泄漏检查。

## 首轮百万组实验

训练和评测各使用独立目录。实验脚本放在同一目录，PyTorch 版本见 linux-cu130.lock。以下训练命令只用于 GPU 已空闲且明确启动训练的情况。默认两个 epoch，同一条训练轨迹累计 10 万、30 万、100 万和 200 万次样本曝光，共 100 万条不同样本。每次先打乱，再按长度分桶。按验证集首选命中选检查点。词库先验为原始候选序号自然对数乘以负权重，不向模型透露候选在列表里的位置。

```sh
python experiment.py --train --data data-v2 --output run-01 --batch-size 192
python score_checkpoint.py --data data-v2 --output run-01 --split valid
```

在 Mac 上用同一份 data-v2、随轻拼发布的模型和脚本目录。将 run-01 中的权重、selected.json、validation.jsonl 和 qp-valid.npz 同步至工作目录。以下命令在仓库根目录执行。Mac 侧使用 torch 2.8.0、numpy 2.2.6、onnx 1.18.0 和 onnxruntime 1.23.2。

```sh
d=build/qp-train
out="$d/round1"
py="$d/venv/bin/python"
"$py" Training/reference.py "$d/data-v2/valid.jsonl" "$out/ms-valid.npz"
"$py" Training/compare.py "$out" "$d/data-v2" valid
"$py" Training/export_trial.py "$out" "$d/data-v2"
```

冻结 calibration.json 后，在训练机执行 `python score_checkpoint.py --data data-v2 --output run-01 --split test`，把 qp-test.npz 同步到 Mac 的同一工作目录。随后执行以下命令。独立测试只用于最终评估，下一轮根据本轮结果做改动时应另留新题。

```sh
"$py" Training/reference.py "$d/data-v2/test.jsonl" "$out/ms-test.npz"
"$py" Training/compare.py "$out" "$d/data-v2" test
"$py" Training/external_check.py "$out" "$d/data-v1/test.jsonl" build/smart/ms
```

同一候选池最多八个选项，未召回的目标计错。ms 表示现有水杉按键重排图，qp 表示实验模型，两者分别用验证集确定是否参考原候选顺序。blend 是两个原始分数的线性组合，权重和词库先验同样只用验证集确定。纯模型结果见 ms_only 和 qp_only。该对比未应用产品中的路由、纠错优先级、超时回退和个性化规则。移出开发环境前仍须验证词库、模型来源及许可。实验 ONNX 输入是二维 ids，接口与客户端现有图不兼容。

## 扩充到一千万组的对照实验

保留现有输入法和上一轮权重。数据来源、许可和用途限制见 [CORPUS.md](CORPUS.md)。所有生成文件均位于忽略提交的 build/qp-train/scale 下。不要发布含个人姓名的词表、训练分片、日志或模型。此实验需要已完成的 v1、v2 数据、构建 v2 时的词库与引擎、回归排除表、固定版本的 LCCC 和 FineWeb-2。Mac 端使用 Python 3.12。

在新的工作目录内准备可选的 local-names.tsv。每行是一个姓名和连写的小写无调拼音，以制表符隔开。只有本人明确要求的姓名进入实验。每个姓名使用 30 条不同提示。如果基础引擎没召回该姓名，训练时才将它加入候选并随机安排位置。该拼音和姓名同时从新测试集中排除，包含这些样本的分片可以还原姓名。词表和训练文件只保留在私有工作区。用户词库另外按主说明文档的 vocabulary.tsv 格式制作。

从仓库根目录执行下列步骤，生成器拒绝覆盖已有目录。不同来源可分别执行。

```sh
d=build/qp-train
py="$d/venv/bin/python"
umask 077
mkdir -p "$d/scale"
"$py" Training/fetch_full_web.py "$d/sources"
"$py" Training/scale_data.py chat dialog --jobs 5 --end 6400000
"$py" Training/scale_data.py web web-start --jobs 3 --end 300
"$py" Training/scale_data.py web web-rest --jobs 5 --start 300 --end 1910
"$py" Training/scale_data.py chat newchat --mode test --start 6400000 --end 6820506 --jobs 1 --limit 11000
"$py" Training/scale_data.py web newweb --mode test --start 1910 --end 1973 --jobs 1 --limit 11000
"$py" Training/entities.py
"$py" Training/terms.py
"$py" Training/local_names.py
"$py" Training/chat_reserve.py
"$py" Training/assemble.py 10
"$py" Training/scale_audit.py
```

每个分片有 40 万聊天、30 万通用网页、15 万带上下文的同音候选、10 万专业领域、5 万姓名或地名。每个分片同音组的任一键序至少对应两种不同的自然原文答案。聊天不足时先使用 v2 中未重复的训练句及剩余短片段。前 300 个网页行组按单句关键词识别领域，每文档最多取 14 段。后续最多取 16 段，也从有四种以上领域关键词的文档中按哈希抽取约三分之一的句子。领域覆盖技术、金融、医疗等，含合成术语例句，首片 5 万条、后续每片 7500 条。人名地名采用合成提示。分片按来源取样，比例相同但难度可能不同。去重基于规范化的上文与目标拼接后的哈希，不处理近似改写。

训练机单独目录放置 train.py、ranker.py、experiment.py、scale_train.py、scale_score.py 和 parts 目录下的文件。旧实验使用同级目录 corpus-v2-a，其中包含 data-v2 和 run-01。每次开训检查 GPU 空闲情况，在每个完整分片后保存断点。若下一分片未准备好则退出，补齐后可重新执行同一命令。每 100 万条做 5000 次更新。两条路线共享首轮参数、AdamW 状态、字符表、批量和学习率计划。对照组重复首片至 500 万次，新增组依次读到第十片。第 2、5 片可同训练步数比较，第 10 片同时增加了数据和训练步数。每组仅一次随机初始化。

```sh
python scale_train.py --train control 5
python scale_train.py --train main 10
python scale_score.py valid
```

将 results 下的验证输出和所选权重取回 Mac 的 scale/results，复制此前同一份验证集的 ms-valid.npz。使用 compare.py 校准，再将 calibration.json 和 bench 中的 test.jsonl、manifest.json 放到训练机实验目录。运行 python scale_score.py test 并取回各组分数。模型选择限于新增组的 200 万、500 万、1000 万三个检查点，按验证集首选命中最高者确定。所有测试组沿用各自验证集选出的词库权重。

```sh
out="$d/scale/results"
bench="$d/scale/bench"
"$py" Training/compare.py "$out" "$bench" valid
# 冻结校准并完成训练机上的盲测打分后继续
"$py" Training/reference.py "$bench/test.jsonl" "$out/ms-test.npz"
"$py" Training/compare.py "$out" "$bench" test
"$py" Training/scale_results.py "$out" "$bench"
"$py" Training/export_trial.py "$out" "$bench"
```

测试仅取未用于训练的新对话和网页，按目标键序保留并排除已用过的验证与测试题。这种筛选会减少高频键序的比例。结果用于模型间的配对比较，不能与上一轮不同题目的百分比直接比较。区间按逐题命中差的正态近似计算，没有估计重复训练、相似文档或同拼音聚类带来的误差。

若某一片末尾未凑够同音对照，同一批原文中此前未入选的短句会从头重新配对。组装器的全局去重集合跨分片保留。最终审计独立复查每个分片的同音目标数、总量、姓名样本数、跨组拼音与文档冲突，以及上文和目标拼接后的重复。存在个人姓名时，可在导出 INT8 后运行下列诊断。需要事先在 scale 下备好与 local-names.tsv 对应的 vocabulary.tsv。该检查只用独立引擎和六个未用于训练的上下文，对训练中指定的姓名做定向检查。模型打分时强制把姓名放在候选末位，同分时排在其他词后面。结果不计入通用准确率。

```sh
clang -O2 -fobjc-arc -ISources -framework Foundation Sources/Engine.m Sources/English.m Training/pool.m -o "$d/scale/localpool"
"$py" Training/name_diagnostic.py
```

## 低延迟对照与 Qwen 教师

运行前按上述流程得到 10 个分片、main-10.pt、selected.json、验证打分和实验报告。教师仅在训练机使用，推理侧并行运行原有 8M 和小型辅助网络。轻拼仅在应用内 Resources/Smart/Compact 目录含有效配置时加载辅助网络。常规构建不带私有实验权重，目录不存在或配置错误时继续使用原模型。实验模型包含按要求指定的姓名样本产生的训练信息，保留在私有区。

先在 Mac 上生成隔离的验证与最终验收数据。finalweb 与前一轮保留行组相同，先去掉前一轮已经抽出的所有文档及键序，再排除训练与验证中的重复。最终集的文件摘要在调参前固定，换数据时需要重新登记。分组和生成过程均不读取已安装输入法、通讯录或输入历史。

```sh
d=build/qp-train
s="$d/scale"
py="$d/venv/bin/python"
"$py" Training/scale_data.py chat finalchat --mode test --start 6560000 --end 6820506 --jobs 2 --limit 16800
"$py" Training/scale_data.py web finalweb --mode test --start 1910 --end 1973 --jobs 2 --limit 50000
"$py" Training/final_holdout.py
"$py" Training/teacher_cases.py
bash Training/compile_fast.sh
```

训练机仍使用同一隔离目录和 PyTorch 环境，补充 transformers 4.57.3 和 safetensors 0.8.0。将 distill.py、fetch_qwen.py、qwen_teacher.py、refine_small.py 和 scale/qwen 下的 pairs.jsonl、probes.jsonl 放入该目录。Qwen 权重取自 [Qwen3-8B-Base 官方仓库固定版本](https://huggingface.co/Qwen/Qwen3-8B-Base/tree/49e3418fbbbca6ecbdf9608b4d22e5a407081db4)，Apache-2.0。只取配置、分词器、模型卡和 safetensors。运行离线打分前核对官方清单摘要，只加载本地文件，禁止加载远程模型代码。下面的命令独占空闲 GPU 顺序运行，下载可与前两次训练同时进行。

```sh
python distill.py --train
python distill.py --train --name compact --width 96 --depth 4 --parts 2 3 4 5 6 7 8 9 10 --epochs 2
python fetch_qwen.py
python qwen_teacher.py
python refine_small.py --train small-8000000 compact-18000000
```

两款模型分别使用 400 万和 900 万条训练样本，每片两遍。它们同时改变了参数量和样本量，不能仅凭差异推断增加参数的效果。先用 16M 的候选分数与原文标签做训练，再各自复制一份，用 6 万对真实语料微调两遍。Qwen 单独编码上下文及两个等长备选，按因果语言模型对候选各 token 的条件对数概率求和。教师验证诊断限定原 8M 和 16M 不同意、二者之一正确、候选汉字数相同且有上下文的题。训练和验证中的这两组数据彼此隔离。

取回 results 中四个最终 pt 文件。

本次还对 109 万参数的两份权重分别测试了 8 字上下文限制。仅限制辅助模型的历史长度，水杉保留原有上下文。完整长度的第一版超过了速度要求，短上下文作为独立配置与其余候选一起在验证集选择。下面的命令在冻结前加入这两组候选。

验证集选择组合权重和候选序号惩罚，在 8000 条混合验证样本上核验原生代码的排序与时延。辅助模型在独立线程执行，用同一台 Mac 的同一基础评分器交替先后顺序。无多候选时跳过计时。准入线为 P95 增加不超过 10% 且绝对值不超过 6 毫秒。最终另外要求按题配对的首选命中率差近似 95% 区间下限大于零。

```sh
out="$s/results"
names="small-8000000 compact-18000000 small-8000000-qwen compact-18000000-qwen"
for name in $names; do
  "$py" Training/export_small.py "$out/$name.pt"
  "$py" Training/paired_speed.py valid "$name"
done
for model in compact-18000000 compact-18000000-qwen; do
    "$py" Training/export_small.py "$out/$model.pt" --context-limit 8
    "$py" Training/paired_speed.py valid "$model-ctx8"
    names="$names $model-ctx8"
done
"$py" Training/paired_speed.py freeze $names
"$py" Training/paired_speed.py final
chosen=$("$py" -c 'import json,sys;print(json.load(open(sys.argv[1]))["name"])' "$out/frozen.json")
bash Training/check_compact.sh "$out/$chosen" > "$s/chosen-replay.log"
"$py" Training/compact_report.py
```

以上循环使用 bash。导出物在 scale/results/Compact 下。私有模型只用于实验，公开前需要另训不含指定姓名的版本并复核数据许可。原始 16M 扩量实验可用 python Training/scale_report.py build/qp-train/scale/results 重新生成报告。

若下载遇到大文件超时，可在下载进程已退出时运行 python resume_qwen.py。它保留已有字节，按 16 MiB 保存剩余部分，仅接受通过官方清单校验的完整权重。若已有外部下载的同一版本完整文件，可放入训练机 qwen 目录后再运行校验。复制训练机 logs/teacher.log 到本机 scale/teacher-run.log 后可在报告中记录分歧题结果。
