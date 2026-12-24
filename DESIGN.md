# 开源输入法怎样处理一次按键

例如键入 `nihaoshijie`，输入法要在应用里标记尚未确认的字母，找出可用读音，比较「你好＋世界」与其他拆法，再把候选显示在光标附近。用户确认后才把汉字交给应用。下面按各环节对照源码和本项目。

## macOS 前端

[鼠须管 SquirrelInputController.swift](https://github.com/rime/squirrel/blob/master/sources/SquirrelInputController.swift) 为输入会话维护 Rime session，处理按键、修饰键和翻页，把 Command 快捷键交还给应用。它用 setMarkedText 更新预编辑内容，用 insertText 提交文字，失焦时收起候选窗并处置未确认的拼音。

[Fcitx5 macOS 前端](https://github.com/fcitx/fcitx5-macos/blob/master/macosfrontend/macosfrontend.swift) 处理了终端、编辑器和 SwiftUI 文本框的差异。其代码注释记录了缺少预编辑文本时退格被处理两次、方向键被吞等问题。它还包含从 UTF-8 光标位置转换到 macOS 文本位置的逻辑。

轻拼的 [控制器](Sources/main.m) 和 [按键状态](Sources/Session.m) 分离。每个客户端有独立的输入串、候选列表和选择位置。所有会话共用只读词库和一个不抢焦点的 [候选窗](Sources/Panel.m)。用户输入时保留真实的拼音预编辑串，失焦时保留原文。需要在文本编辑、浏览器、终端和多屏窗口分别验证。

## 索引和整句

[librime Prism](https://github.com/rime/librime/blob/master/src/rime/dict/prism.cc) 用只读映射的双数组字典树查拼写前缀。[ScriptTranslator](https://github.com/rime/librime/blob/master/src/rime/gear/script_translator.cc) 生成音节图，查询词典和用户词典，再组合整句。[libime 的 PinyinContext](https://github.com/fcitx/libime/blob/master/src/libime/pinyin/pinyincontext.cpp) 在输入改变时更新切分图，复用词典匹配缓存，通过解码器从多个路径中产生候选，还维护上下文和用户选过的词。

[小麦注音的算法文档](https://github.com/openvanilla/McBopomofo/blob/master/algorithm.md) 展示了更简单的存储方式。预先按读音排序，映射文件后直接二分查找，使用词的分数为输入序列选路径。注音与拼音的分音方式不同，这里的存储和路径搜索思路可以复用。

轻拼的 [索引生成器](Tools/lexicon.py) 把拼音、词语、代价和音节边界存成有序记录。文件开头保存记录偏移量。[引擎](Sources/Engine.m) 从每个可达位置逐字母二分缩小范围，没有匹配就停止该分支。每个终点只保留总代价最低的前驱，末尾回溯得到首选句。单引号要求相应位置必须是音节边界，所以 `xi'an` 能排除「先」。完整全拼路径不存在时，再用高频简拼和补全索引扩展路径。这样 nhsj 和 nihaosj 都可以组成“你好世界”。

基础查词无需运行时解析或启动模型。映射文件仍会占用驻留页。只按词频和词长打分时，同音短语可能排错，例如「吃晚饭」和「吃完饭」需要上下文。当前保留分段选词和本地补充词表，给用户纠正的途径。

## 本地候选重排

[智能选词](Sources/SmartRanker.mm)在词库查词之后、个人学习之前运行。它筛选完整覆盖拼音的中文项，最多取 16 个。对于 4 到 8 位的简拼，如果所有完整候选前两个字都相同，且首选由多段组成或有上文，就另查几种前半段的组合，最多比对 32 项。用独立只读映射查片段，避免共享英文补全状态。

全拼组句时，[引擎](Sources/Engine.m)给同一条分词路径产生的候选标注前缀长度。智能选词会在相同音节边界内尝试不同的分词，每段最多取五个词，每个位置保留代价最低的十个不同的前缀。相邻相同的单字在搜索时稍微降低代价，给叠词留出空间。这样即使最初切成「需要有＋话」，仍能尝试「需要＋优化」。显式音节分隔符、逐字选择和英文直输不参加搜索。

水杉 8M 把多种读法放在一棵前缀树里一次评分。只有末词不同时，把前半句作为上文比较末词。分词或前面的字也发生变化时，按整句评分，平均字分之差乘以句长至少为 0.8 才提升新组合。原路径的末词按每字 0.2 的分差判断。没有上文时，自动拼接的简拼允许每字领先 0.6 的组合成为首选；直接匹配的整词保留原首选。提升候选时保留原来的词和分段选项。

单独的串行队列异步加载、推理和释放，最多有一次计算在进行。主线程只等待本次结果，超时后不更新已显示的列表。

每个 [Session](Sources/Session.m) 分开维护上文。只有 [Client](Sources/Client.m) 提交成功后才追加，下一次开始组词时核对光标位置。模型不访问个人学习数据库，切换开关会使所有会话的旧上文失效。

## 模糊音与选字

[Rime 的拼写运算](https://github.com/rime/home/wiki/SpellingAlgebra)在编译输入方案时从音节派生拼写。[Fcitx 拼音](https://github.com/fcitx/fcitx5-chinese-addons/blob/master/im/pinyin/pinyin.h)分别配置平翘舌、前后鼻音和常见错拼。轻拼复用已有的只读词库，在查询时生成有限的拼音变体，不为每种错拼复制词条。

[引擎](Sources/Engine.m)先查原拼写，再尝试至多 12 种单处替换和 12 种双处替换。变体只查全拼路径，重新计算单引号位置并验证音节边界。多字结果中的修改要落在词库的多字词中，每改一处在路径总代价上加 180。首屏最多加入一项建议，单音节保留原首选。若整词明显优于原拼写的低频结果，可以优先显示。选择时消耗原始输入长度，个人学习也按用户实际输入的拼音记录。

[逐字模式](Sources/Session.m)从原全拼路径提取音节，按读音筛选单字。每次选择仅更新预编辑文本和候选位置，退格可以恢复上一字所在的页码。选完一起提交，沿用本机学习的长度限制、暂停开关和安全输入检查。

在近音规则之外，[引擎](Sources/Engine.m)对 4 到 22 个字母的输入尝试一次邻键替换、相邻交换、插入或删除。每次输入最多检查 1400 个拼法，二分查询高频整词，保留可以准确匹配的句首或句尾。显式音节边界和已有的高频全拼优先。

[英文候选](Sources/English.m)按前两个字母查常用词，再在按需映射的系统英文词典里按行二分。混输将可解码的中文前缀与常用英文后缀合并。英文模式直接把普通按键交给当前应用，不查询词库、不设置预编辑文本。只有中文模式会显示英文候选。候选栏默认每行八项，三行模式中数字选择当前行，鼠标按实际位置选择。

[中英文状态](Sources/InputModes.m)从 InputMethodKit 接收修饰键事件。组合键或输入会话切换会取消待处理的 Shift。应用记忆按需启用，通过工作区激活通知更新状态。延时恢复检查只针对明确记为中文的应用和系统 ABC，切换到其他应用后失效。

## 既有词库

[scel2txt 的解析代码](https://github.com/lewangdev/scel2txt/blob/master/scel2txt.py) 展示了标准搜狗细胞词库的 UTF-16 拼音表、同音词分组和扩展字段。轻拼从文件头读拼音项数和同音词分组数，顺序解析并核对词条数。这样可以处理这台机器上的两种词表起始位置，并跳过末尾的附加数据。未支持的格式会跳过并报告。

上述项目用作设计参考。程序未链接 Rime、Fcitx 或其他输入法运行库。词表来源另见 [数据说明](Data/NOTICE.md)。


## AI 快捷栏

[AssistantBar.m](Sources/AssistantBar.m) 与普通输入复用同一个候选窗。只有用户按快捷键时才会创建快捷栏，草稿操作在选择桌面应用后读取相应的选区或剪贴板。终端命令仅用 insertText 插入固定文本，由用户确认执行。

[Codex 的应用链接](https://developers.openai.com/codex/app/commands/#deep-links)使用 prompt 参数。[Claude 和 Claude Code](https://support.claude.com/en/articles/14729294-open-claude-desktop-with-a-link) 使用 q 参数。草稿按单个 URL 参数编码。通过 NSWorkspace 指定目标应用标识符，未设置工程路径，也不会在找不到应用时尝试浏览器。测试把链接交给内存中的模拟接收器，覆盖了换行、中文、加号以及形似额外参数的正文。

写作操作需要再选一次服务，确认后 [WritingTask.m](Sources/WritingTask.m) 启动本机命令行工具，通过标准输入传入文字。候选窗预览返回结果，替换时核对选区范围和原文。取消时丢弃回调并请求终止进程。测试通过模拟接收器及独立脚本覆盖数据传递，无需真实账号。

[QuickText.m](Sources/QuickText.m) 将自定义短语与常用词合并，在请求快捷项时检查文件修改时间。剪贴板历史默认关闭，开启后才启动定时器，最多保留 12 条纯文本，清空或关闭时移除内存列表。
