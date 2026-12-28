# 字在候选排序语料 v2

本批用于内部实验。使用公开数据和公开词库，不含用户学习记录、安装版扩充词库、第三方输入法输出、模型权重或可执行程序。

## 来源和许可

- 聊天取自 Wang 等人发布的 [LCCC-base](https://github.com/thu-coai/CDial-GPT)，通过 [silver/lccc](https://huggingface.co/datasets/silver/lccc/tree/5bd582fa28cd7143f2f9c852e08e23089d677c44) 的 lccc_base_train.jsonl.gz 获取。只读训练文件。数据卡标注 MIT，附项目原文 LCCC-LICENSE。聊天 ID 中的数字是该文件中从 0 开始的对话行号。
- 网页取自 Hugging Face 的 [FineWeb-2](https://huggingface.co/datasets/HuggingFaceFW/fineweb-2/tree/af9c13333eb981300149d5ca60a8e9d659b276b9/data/cmn_Hani/train)。本数据库包含来自 FineWeb-2 的信息，数据库依 [ODC Attribution 1.0](https://opendatacommons.org/licenses/by/1-0/) 提供。本次仅使用 cmn_Hani/train/000_00000.parquet 的前 300 个行组作为抽样范围，按配额提前结束，代表性有限。保留原始文档 ID。文件片段及元数据各有独立 SHA-256。
- 候选由字在公开版词库生成。相关来源和许可见 LICENSE、Data/NOTICE.md 及 Data/*-LICENSE。credits.tsv 每行依次为样本 ID、来源和对话行号或网页文档 ID。原文和候选均可能包含错误、不当内容或个人信息，过滤不能保证完全清除。分发前另行审查原始内容、许可和署名。

## 样本和限制

1. 将对话的每个发言分别断句，每段对话最多保留一句。网页只取前 3000 个字符，每篇文档最多保留五句。只保留长度 5–23 的中文片段，排除含数字或网址的片段以及部分广告、套话和重复串，繁体转简体。
2. 上文取自同一句的前半段，或为空。使用 pypinyin 给整句自动标音，对目标片段拼接全拼，用字在补全最多八条完整候选。只接受客户端基础汉字范围的文本。目标可能跨词边界，原句用字与拼音未经人工逐条验证。这里没有用户真实点击、错拼、简拼或跨消息上下文。
3. 按目标拼音的稳定哈希划分，同一文档的后续片段若分属另一组则丢弃。禁止跨组重复原始文档 ID、规范化句子和目标拼音。排除既有固定评测、历史和上一轮独立验证题，以及 v1 验证和测试中的原文、目标和键序。未检测整篇近似重复和同义改写。
4. 训练仅保留原目标自然出现在候选、且有至少一个竞争项的样本。验证与测试保留没有召回或只有一个候选的情况。只从训练集建立字符表。使用验证集调参，测试集留作最后评测。语料中的候选原始顺序未经过已发布模型的重排，不能拿训练集命中率表示实际准确率。
5. 包含 train.jsonl、valid.jsonl、test.jsonl、tokens.json、credits.tsv、manifest.json 和 audit.json。每个 JSONL 对象含 id、context、keys、target、choices。用配套训练脚本执行 `python train.py --data /path/to/data-v2` 可在 CPU 检查完整性，不启动正式训练。
