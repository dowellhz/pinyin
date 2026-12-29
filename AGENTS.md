# AGENTS.md — 字在输入法（字在）代码与工程规范

本文档定义字在输入法（简称「字在」，macOS 与 iOS 原生离线简体拼音输入法）的架构边界、代码规范、性能隐私红线与验证流程。所有自动代理（Agents）与贡献者在修改代码、训练模型或整理文档前须严格遵循以下约定。

---

## 一、架构分层与跨平台边界

1. **核心引擎跨平台共享（`Sources/`）**
   - 词库解码（`Engine.{h,m}`、`ShortWords.h`、`ShortEdits.h`）、8M 原生推理与候选重排（`SmartRanker.{h,mm}`、`NativeRanker.hpp`、`CandidateTree.hpp`、`ReadingSearch.hpp`、`Variant*.hpp`）、英文与混输（`English.{h,m}`）、个人词频学习（`Learning.{h,m}`）、快捷短语（`QuickText.{h,m}`）及输入状态机（`Session.{h,m}`）由 **macOS 与 iOS 共同复用**。
   - 核心层仅允许依赖系统底层原生库（`Foundation`、`Accelerate`、`CommonCrypto`、`sqlite3` 及 C11 / C++17 标准库），**严禁引入任何第三方运行时框架或包管理器依赖**（如 CocoaPods、外部推理动态库等）。
2. **平台前端严格隔离**
   - **macOS 前端**：`main.m`、`Controller.{h,m}`、`Client.{h,m}`、`Panel.{h,m}`、`Layout.{h,m}`、`InputModes.{h,m}`、`Install.{h,m}`、`Registration.{h,m}` 负责 `InputMethodKit`、`AppKit` 与安装注册逻辑。
   - **iOS 前端（`iOS/`）**：宿主应用与 `UIInputViewController` 键盘扩展只负责 `UIKit` 触控交互、候选栏渲染、App Group 配置同步与系统引导，不复制底层查词或模型推理逻辑。
   - 共享文件中确需区分平台特性时，统一使用 `#include <TargetConditionals.h>` 并以 `#if TARGET_OS_OSX` / `#if TARGET_OS_IOS` 最小化包裹，确保两套平台改动互不破坏。

---

## 二、性能、内存与资源预算红线

| 指标 | 硬性要求 |
|---|---|
| **网络访问** | 运行时 **100% 离线**（macOS 输入法进程与 iOS 键盘扩展均严禁发起任何网络请求） |
| **按键响应延迟** | 主线程同步等待推理预算 **≤ `6 ms`**，全按键交互中位延迟目标 **`< 2 ms`** |
| **模型与只读资源** | 随包 8M INT8 模型（`lm.qpc`）保持 `~8 MB` 量级；词库与索引一律通过只读 `mmap`（`NSDataReadingMappedAlways`）按需访问 |
| **iOS 扩展内存安全** | 键盘扩展常驻物理内存须严格控制在 iOS 扩展内存红线以内；收到 `didReceiveMemoryWarning` 或空闲超时须立刻释放推理缓存并平滑回退基础词库排序 |

- **启动零反序列化**：禁止在启动阶段将数十万词条解析成 Objective-C 对象或字典；所有大体积数据必须在编译期（`Tools/lexicon.py`）生成紧凑二进制结构，运行时原地二分或游走查找。
- **异步晚到结果校验**：工作队列在 `60 ms` 窗口内补发重排结果（`lateRanking`）前，必须在主线程核对请求代数、当前拼音串、页码与光标/焦点状态；用户已选词、翻页或切换输入框时立即丢弃旧结果，绝不造成候选闪烁跳变。

---

## 三、隐私与输入安全铁律

1. **绝不读取宿主文档全文**：前文语境仅在会话内存中保留由字在刚刚上屏的纯中文字符（最多暂存 64 字、模型评分窗口 32 字），切换焦点、光标跳动、空闲超 15 秒或进入安全输入状态时立即清空。
2. **安全输入零留存**：检测到密码框或系统安全输入（macOS `IsSecureEventInputEnabled()` / iOS `secureTextEntry`）时，必须跳过个人词频记录、暂停上文记忆与剪贴板历史。
3. **可控的本机学习**：`LearnedWords` 仅记录用户确认上屏的 `1–6` 字纯中文词组及同应用相邻搭配（自动定长淘汰旧记录），不记录按键时间戳流水，且必须支持随时暂停学习与单事务彻底清空。

---

## 四、编码风格与编译规范

- **语言与编译标准**
  - Objective-C / Objective-C++ 统一开启 **ARC（`-fobjc-arc`）**；C 代码遵循 **C11**，C++ 代码遵循 **C++17**，生产构建默认启用 `QP_NATIVE_ONLY`（Apple `Accelerate` 原生推理后端）。
  - 所有源码与测试必须通过 **`-Wall -Wextra -Werror`** 零警告编译。
- **代码组织与命名**
  - 头文件只暴露必要的类、结构体与协议；文件内辅助函数一律声明为 `static`、`static inline` 或放入匿名 `namespace`，杜绝未使用的内部声明。
  - 保持紧凑、直白、无冗余抽象的工程风格：优先写清晰的数据流和边界断言，不为单一调用点设计多层包装类，不添加无信息量的模板式注释（注释只解释「为什么这样设计」和关键边界不变量）。
- **构建脚本与校验**
  - `Tools/` 下的构建辅助脚本仅使用 **Python 3 标准库**，保证在任意安装了 Xcode Command Line Tools 的洁净机器上可一键编译。
  - 更新随包模型或读音索引时，必须同步更新并通过 `Tools/smart.py --check-bundle` 的 SHA-256 清单与文件集合强校验。

---

## 五、评测、公开仓库脱敏与许可合规

1. **严禁针对评测集刷分或特判**：禁止把 `MobileBench/` 或 `Tests/` 中的测试原句硬编码进词库或解码分支。任何模型、词库或解码器改动，均须检查完整 8 类题型（短词、长句、单字、键盘错拼、易混音、简拼、混拼、后半句）是否存在翘翘板退步。
2. **公开仓库脱敏要求**：提交到 Git 的所有源码、脚本、文档、测试数据与 Commit Message 中，**严禁包含个人真实姓名、本机用户目录绝对路径（如 `/Users/...`）、内网 IP / 训练机登录信息或内部代号**。
3. **词库版权与分发边界**：
   - 默认构建（`./build.sh`）、CI 与公开发布的安装包只能包含 `Data/` 下具备明确开源授权的公开词表（详见 [Data/NOTICE.md](Data/NOTICE.md)，整体遵循 [MIT](LICENSE)）。
   - `./build.sh --local` 会合并 macOS 系统内置词典，生成的 `words.bin` **仅限用户本机自用，严禁提交入库或随 Release 安装包公开分发**。
4. **文档排版规范**：新增或更新 Markdown 文档时保持结构清晰、层级克制，优先使用简洁表格和短列表，文件引用统一使用准确的相对路径，技术说明通俗直白、避免堆砌晦涩术语。

---

## 六、常用构建与测试命令

```sh
# 1. macOS 默认公开词库版构建与自检
./build.sh
python3 Tools/smart.py --check-bundle build/QingPin.app
build/QingPin.app/Contents/MacOS/QingPin --check

# 2. macOS 全量单元与逐键排序回归测试
./Tests/run.sh

# 3. macOS 图形安装器构建（公开分发版）与本机扩充词库版
./installer.sh
./build.sh --local

# 4. iOS 键盘扩展与宿主应用构建（详见 iOS/）
./iOS/build.sh
```
