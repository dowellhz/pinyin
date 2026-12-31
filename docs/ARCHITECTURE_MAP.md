# 字在输入法工程索引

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
