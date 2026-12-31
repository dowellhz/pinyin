# 字在输入法工程索引

## 一次选词经过哪些步骤

对照[首页结构图](../README.md#拼音怎样变成汉字)，可以用三个问题追踪一次输入。哪些字词能匹配这串按键？哪一种说法更符合上文？选中后还剩多少拼音？

| 步骤 | 程序怎样处理 | 代码入口 |
|---|---|---|
| 1. 接收按键 | 会话保留原始按键，另算查词用的键串。Mac 双拼可先展开读音，iOS 九宫格从数字查可能的音节。分号快捷短语走单独的命令路径 | [Session.m](../Sources/Session.m) 的 `update:committing:`、[QuickText.m](../Sources/QuickText.m) |
| 2. 找候选 | 构建时把公开词表编成 `words.bin`，运行时只读映射。引擎按读音、词频和切分方式找候选。例如 `fangan` 可以切成 `fang + an`（方案）或 `fan + gan`（反感） | [lexicon.py](../Tools/lexicon.py)、[Engine.m](../Sources/Engine.m) 的 `lookup:` 和 `lookupT9:` |
| 3. 合并 Mac 扩展词 | 手动新增和文件导入共用扩展词库。启用的词条按全拼和多字简拼建索引。当前查词键完整命中时，最多取 64 个扩展词，按权重排在前面，再补上文字不重复的内置候选 | [UserEntries.m](../Sources/UserEntries.m) 的 `previewFile:error:`、[Engine.m](../Sources/Engine.m) 的 `parseVocabulary:into:error:` 和 `_extra[input]` |
| 4. 比较不同说法 | 扩展词独占最高权重时跳过模型。最高权重并列时，`rankCustomTie` 只在并列词中比较。普通候选可由本地模型结合上文打分。拼长句时，引擎还会沿不同分词路径组出新候选，边搜索边比较得分 | [SmartRanker.mm](../Sources/SmartRanker.mm) 的 `rank:input:context:state:` 和 `runNeuralWordLatticeBeam`、[NativeRanker.hpp](../Sources/NativeRanker.hpp) |
| 5. 应用本机偏好 | 启用学习时，已学词组可参与普通拼音组词。显示前，个人词频、相邻搭配、置顶和降低排序还可能调整候选顺序 | [Session.m](../Sources/Session.m)、[Learning.m](../Sources/Learning.m) |
| 6. 处理选择 | 每项同时带文字和覆盖的按键数 `consumed`。在 `shurufa` 中选「输入法」用完 7 键，选「输入」只用 5 键，剩下 `fa` 继续查词。「输入」可临时作为下一段的上文 | [Candidate.h](../Sources/Candidate.h)、[Session.m](../Sources/Session.m) 的 `chooseCandidate:` |
| 7. 确认上屏 | Mac 通过输入法客户端写入，iOS 键盘通过文本代理写入。确认成功后才记录符合条件的选择。暂停学习或处于安全输入状态时跳过学习 | [Client.m](../Sources/Client.m)、[KeyboardViewController.m](../iOS/Keyboard/KeyboardViewController.m) |

### 同一串拼音为什么有不同首选

下表用公开词库和随包模型做[离线回放](../MobileBench/probe.m)，另用临时词库导入 [CSV](MAC_GUIDE.md#导入个人词库) 数据行 `便衣,bian yi,`。各行均未叠加个人学习，智能模式等待排序完成。

| 按键 | 上文 | 条件 | 前三项 |
|---|---|---|---|
| `bianyi` | 无 | 基础查词 | 编译、变异、便衣 |
| `bianyi` | 病毒发生了 | 智能选词 | 变异、编译、便衣 |
| `bianyi` | 这段代码还没有 | 智能选词 | 编译、便宜、变异 |
| `bianyi` | 病毒发生了 | 启用导入分组，跳过模型重排 | 便衣、编译、变异 |
| `by` | 病毒发生了 | 同一分组，简拼命中 | 便衣、不要、不用 |

停用示例分组后，`bianyi` 的基础首选恢复为「编译」。内置词库本来就有「便衣」，所以停用分组只撤掉了导入词的优先级。「便衣」仍能作为普通候选出现。

### 词库首选什么情况下会变

- **导入词并列**　[引擎](../Sources/Engine.m)按查词键分别计算权重。最高权重有 2–8 个扩展词并列、字数相同且有上文时，[智能排序](../Sources/SmartRanker.mm)只给这组候选打分。最佳分至少领先其余候选 1.0 才调整首选，否则保留导入顺序。单独命中的扩展词、低权重词和内置词都不参与这次比较。
- **短词纠错**　没有上文、按键不能完整切成全拼且首选是二字纠错词时，[拼写搜索](../Sources/VariantRanker.hpp)也会核对首选的键盘纠错依据。另一种读法有竞争力但不足以替换时，保留为第二候选。能完整解释按键、模型评分更高的较长混拼仍有机会排第一。

### 模型没算完怎么办

[智能排序](../Sources/SmartRanker.mm)的同步等待预算为 6 ms。关闭智能选词或模型尚未就绪时，基础查词仍可用。超时后先返回已完成的中间结果，没有中间结果就沿用原候选。

部分拼写变体和九宫格请求允许在 60 ms 内补充排序。[会话](../Sources/Session.m)会核对请求、拼音串和选择状态。继续打字、翻页、选词或切换客户端使旧请求失效，晚到结果不会自行上屏。若候选正确但文字没有写入，请继续看[输入框与上屏回归](INPUT_RECOVERY.md)。

## 运行时边界

| 边界 | 入口与依赖 |
| --- | --- |
| 跨平台引擎 | [Engine](../Sources/Engine.h) 负责查词，[Session](../Sources/Session.h) 管理输入状态，[SmartRanker](../Sources/SmartRanker.mm) 负责离线重排。客户端绑定、失焦和 IMK 状态只在 macOS 编译 |
| 候选与学习 | [Candidate](../Sources/Candidate.h) 提供候选数据类型。[Learning](../Sources/Learning.h) 依赖候选类型，宿主可以管理词库，无需链接查词引擎 |
| Mac 输入法 | [Controller](../Sources/Controller.m) 路由按键及候选交互，[Client](../Sources/Client.m) 处理宿主标记和上屏。网页兼容性见[输入回归](INPUT_RECOVERY.md) |
| Mac 商店宿主 | [Host](../macOS/Host.m) 提供安装引导，[工程生成器](../macOS/project.py) 组装沙盒宿主和输入法。官网版使用 [build.sh](../build.sh) |
| iOS 宿主与键盘 | [生成器](../iOS/gen_xcodeproj.py) 分开列出两套目标。[共享配置](../iOS/Shared/QPSharedConfig.m) 管理 App Group。[键盘](../iOS/Keyboard/KeyboardViewController.m) 通过[会话锚点](../iOS/Keyboard/QPMarkedAnchor.h) 校验正在编辑的范围 |

共享代码和 Mac 文件仍沿用现有相对路径。添加共享源文件时检查 iOS 两套目标、[Mac 测试脚本](../Tests/run.sh)、[CI](../.github/workflows/ci.yml) 和离线评测脚本。独立工具使用显式文件清单，不能只检查主程序能否编译。

## 构建与隐私

- [公开配置](../Store.xcconfig)提供中性标识。分发使用忽略入库的同级文件 `Store.local.xcconfig` 指定已注册的 `ZIZAI_BUNDLE_ID`。商店宿主、扩展标识和 App Group 需成套核对，参见 [iOS 构建步骤](../iOS/README.md)。
- iOS 两个目标各自打包隐私清单。CI 检查源文件是否入库，[iOS 构建](../iOS/build.sh) 检查最终产物。Debug 使用 C11、C++17 和零优化，Release 采用三级优化。
- 每次 iOS 组字重新生成密钥，内存只保存固定数量的锚点校验值。会话清空和销毁时清除密钥与临时缓冲区。前后文锚点仅用于判断编辑位置，不参与候选预测或学习。
- 普通包使用 Apple 原生推理。[旧对照后端](../Training/solo/ReferenceRanker.hpp)与[压缩模型对照](../Training/solo/CompactRanker.hpp)位于训练目录，需要历史对照时单独编译。

## 回归入口

- [Mac 客户端模拟](../Tests/ClientMocks.inc)和[网页用例](../Tests/WebInputTests.inc)由 [ClientTests](../Tests/ClientTests.m) 统一执行。
- [iOS 模拟代理](../iOS/Tests/KeyboardMocks.inc)、[重排模拟](../iOS/Tests/RankingMocks.inc)和[锚点用例](../iOS/Tests/MarkedAnchorTests.inc)由 [iOS 验证程序](../iOS/Tests/verify_ios.mm) 统一执行。
- [离线评测](../MobileBench/suite/)用于候选质量回归，[模型说明](../Training/MODEL.md)记录训练和评测口径。离线命中率不能表示某一个浏览器的上屏成功率。
