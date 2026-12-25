# 跨输入法回放

要比较不同输入法，先统一一个可以直接观察的结果。给每个输入法相同的小写字母，最后只按一次空格。只有输入法接收了空格、返回完整目标、没有剩余组字时才算命中。一次提交了部分文字、仍有拼音或原样返回拼音都无法得分。没有候选接口时不推算前三或前八。

## 无桌面的引擎回放

从仓库根目录运行。需要 Apple Silicon Mac、Xcode 命令行工具、Python 3、Node.js 18 及以上。脚本自动校验 `Resources/Smart` 中的轻拼 8M 权重，使用系统 Accelerate 框架。默认回放全程离线，不启动任何输入法、客户端或服务，不读取剪贴板和个人学习库。

```sh
./MobileBench/headless.sh
./MobileBench/headless.sh --split holdout --delay 35
./MobileBench/headless.sh --external build/external.tsv
```

默认使用当前源码重新编译轻拼，生成公开词库，启用和关闭智能排序各运行一次。每道题新建 Session，回放按键，记录候选和空格提交。用 `--local` 可只读使用本机已安装轻拼的 words.bin，仍然运行当前源码和固定模型。默认间隔为每个字母前额外等待 5 ms，0 为压力测试。按键 P95 仅覆盖程序处理字母的耗时。

开发集 800 题中 720 道无上文题参与比较。历史验证集另有 180 道无上文题，已用于过往评估。预填文字不能复现不同输入法先前的提交历史，故两组都排除有上文的题。学习题只计初次输入。可用独立 TSV 追加测试，使用五列文件头 `id`、`group`、`context`、`keys`、`target`，制表符分隔，格式见 [外部数据准备](suite/AUDIT.md)。每次指定外部文件时只跑该文件。结论仅限本批输入，不代表用户体验总分。

## 使用有授权的候选 SDK

```sh
./MobileBench/headless.sh --adapter "引擎甲=/absolute/path/to/adapter" --adapter "引擎乙=/absolute/path/to/another"
```

适配器是自备的可信本地可执行文件。程序将整批请求写到标准输入，随后关闭输入，按顺序从标准输出读取每题一行 JSON。日志请写到标准错误。缺题、错序或进程失败时中止，不给故障引擎打零分。

请求只含题号、按键和额外间隔毫秒数。正确答案留在评分端。

```json
{"id":"X01","keys":"nihao","delay":5}
```

响应中 `handled` 表示空格是否被接收，`remaining` 表示仍在组字的部分。若可观察，`candidates` 记录按空格前的有序列表和每项实际消耗的拼音长度，`times` 记录各字母的处理毫秒数。两字段均可整批省略。候选只有消耗全部字母且与目标一致才算命中。没有实际空格行为的 SDK 不宜模拟此项当作零售版成绩。

```json
{"id":"X01","handled":true,"commit":"你好","remaining":"","candidates":[{"text":"你好","consumed":5}]}
```

## 测试已安装的 macOS 输入法

零售版必须在专用 macOS 登录会话或虚拟机中测试。不要在正在打字的日常桌面运行全量测试。测试会临时获取焦点，输入法可能弹出自己的候选窗、联网及记录词频。请使用空白测试账户，统一简体中文全拼、词库状态、学习和网络设置，只用非敏感题目，并记录操作系统、版本及设置。

```sh
# 只检查输入源，不安装或切换
./MobileBench/headless.sh --check-mac

# 以下会使用图形桌面，仅在独立测试会话内运行
./MobileBench/headless.sh --isolated-mac qingpin,sogou,baidu --delay 35
```

程序从 macOS 已启用且可选的输入源中按 ID 查找。搜狗使用 `com.sogou.inputmethod.sogou.pinyin`，百度使用 `com.baidu.inputmethod.BaiduIM`，轻拼使用 `local.inputmethod.QingPin.pinyin`。这些标识来自所检查的版本，其他版本可能变化。仅下载解压不等于已注册。所有目标都可用时才开始回放，程序不会代为安装。

[MacReplay.swift](MacReplay.swift) 将事件直接交给透明测试窗口的 NSTextInputContext，不全局发送按键。开始前用 ni 检查组字、Esc 取消。未组字、焦点改变或输入源错误时中止。正常退出时尝试恢复原输入源和应用。只读取私有文本框的提交结果和剩余组字，不读取其他窗口。macOS 一般不会通过该接口交出候选列表，故桌面模式只比较一次空格上屏。应比较报告中的各个 macOS 行，避免把不同环境、不同词库或 SDK 的结果当作同一产品实测。

## 输出与校验

每次写入独立的 `build/headless/时间.随机串/` 目录。查看 `summary.json` 的逐组结果、每两组各自独赢题数和 `逐题.csv` 的实际文字及残留。名次 0 表示前八未中，空白表示未观测。目录还包含请求、各引擎原始 JSONL、模型与词库摘要。适配器或测试输入可能含敏感信息，这些文件不随源码发布。

```sh
node MobileBench/suite/test_headless.js
```

## 只有候选接口时怎样横评

拿不到实际空格上屏结果时，另用文本命中评估。每个引擎输出 JSONL，包含题号 `id` 和有序字符串数组 `texts`，或与轻拼探针相同的 `candidates` 数组。使用完全相同的无上文题，严格按题号对齐。空数组计未命中，缺题和重复题将停止评分。只做 Unicode NFC 归一化，不忽略大小写、标点或空格。此项无法验证拼音是否全部消费，不能替代空格上屏率。

```sh
python3 MobileBench/suite/text_rank.py 题库.tsv 轻拼=qingpin.jsonl 引擎乙=other.jsonl
python3 -m unittest MobileBench.suite.test_text_rank
```

未确认接口有相同分页和出词逻辑时，只比较首选，并记录少于八项的数量。按原顺序和逆序各跑一次检查学习和缓存效应。分别报告词、短句、长句、简拼、纠错等场景。各模式保持相同的网络条件和空白学习历史。只有确认实际客户端行为、按键间隔、候选等待预算和功能开关一致，才可比较速度、上屏效率及客户端质量。

使用独立语料避免直接从被测词库取题。以下命令从 [UD Chinese GSDSimp](https://github.com/UniversalDependencies/UD_Chinese-GSDSimp) 的训练文件取三个长度组各 100 道，用语料自带的 Translit 注音。每个原句至多选一条，按固定哈希顺序抽样，额外的五列或七列 TSV 文件用于排除旧题。英文、标点混杂的分句不参与，语料自带拼音可能有误。分发抽取内容时应保留作者、来源、切分与注音处理说明，沿用 [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/) 许可。

```sh
python3 MobileBench/suite/neutral.py zh_gsdsimp-ud-train.conllu build/neutral.tsv \
  MobileBench/cases.tsv MobileBench/suite/dev.tsv MobileBench/suite/holdout.tsv
```

词库试验只用独立来源的词频或人工确认的自定义词。保留公开版为对照，一次只改一种策略，记录首选新增、退步、前八覆盖、内存和延迟。已经看过成绩的样本用于回归，下一轮再抽未用于调参的样本。不要将评测答案或其他输入法的输出导入词库。
