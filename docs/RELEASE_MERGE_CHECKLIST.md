# 正式版合入注意事项清单（引擎与 `ModernLMv2-8M` 升级）

本文档供负责正式发版合入的代理（Agent）与维护者核对本次核心引擎、`ModernLMv2-8M`（`QPCAUS10`）模型升级及九宫格/个人词频整句融合改动，确保合入、签名打包与 GitHub Actions CI 一次通过。

---

## 一、发布前已入库构建输入与工作区清洁度核对

当前仓库已完整跟踪核心引擎层（`Sources/`）、macOS 与 iOS 平台前端（`Sources/Client.{h,m}`、`Sources/Controller.{h,m}`、`iOS/`）、词表与模型资源（`Data/`、`Resources/`）、构建校验脚本（`Tools/`）及训练模块（`Training/`）。每次正式发版或打 Tag 前请重点核对以下两项：

### 1. 关键构建输入文件完整性核对

确认以下构建输入均处于 Git 已跟踪且无意外缺失状态（漏缺会导致编译失败或纯声母索引被跳过）：

| 相对路径 | 用途说明 | 关联校验 |
|---|---|---|
| [../Data/initials.tsv](../Data/initials.tsv) | `3,438` 条 MIT 开源授权的 `3..8` 字高频完整口语短语，仅供 `words.bin` 中 `@` 纯无元音声母命名空间使用 | 已纳入 Git 并在 [../Data/NOTICE.md](../Data/NOTICE.md) 登记开源授权说明 |
| [../Sources/T9SyllablePrior.h](../Sources/T9SyllablePrior.h) | iOS 九宫格（T9）合法音节单字/起首/二元先验查表 | 已纳入 Git，被 `Engine.m` 与 `SmartRanker.mm` 在 `TARGET_OS_IOS \|\| defined(QP_ENABLE_T9)` 下引用 |
| [../Sources/T9MlpWeights.hpp](../Sources/T9MlpWeights.hpp) | iOS 九宫格候选与词格重排轻量 MLP 权重（含错拼误报正则化） | 已纳入 Git，被 `SmartRanker.mm` 引用（`-ISources` 自动检索） |

### 2. 切勿误提交的本地临时审查草稿

发版提交时**请勿盲目使用 `git add -A`**。先执行 `git status --short` 检查 `docs/` 下是否存在无需随正式版入库的未跟踪临时审查草稿（如 `docs/*_REVIEW.md`、`docs/IME_SYSTEM_AUDIT.md`、`docs/MACOS_STABILITY_TESTS.md`），仅暂存正式跟踪的源码、资源与文档。

暂存后运行 `python3 Tools/check_doc_links.py`。脚本只读取 Git 暂存区，检查 Markdown 正文中的相对文件和目录链接，不校验外部网址或页内锚点。修改训练说明时，把引用的实验报告、曲线和原始表格一并暂存。未暂存的文件即使本地存在，检查也会报缺失。

---

## 二、模型资源与 SHA-256 清单强绑定约束

[../Tools/smart.py](../Tools/smart.py) 与 `Training.solo.train8 verify` 对随包模型和派生索引执行字节级 SHA-256 强校验。以下文件**必须成套原样提交**，合入过程中切勿单独修改其中某一项或用旧脚本重新导出覆盖：

| 文件路径 | 规格 / 格式 | 作用 |
|---|---|---|
| [../Resources/Smart/lm.qpc](../Resources/Smart/lm.qpc) | `8,080,736` B（`QPCAUS10`） | `ModernLMv2-8M` Full-INT8 原生量化权重（macOS 与 iOS 共享） |
| [../Resources/Smart/model.json](../Resources/Smart/model.json) | JSON 元数据 | 模型格式、上下文窗口（32 字）与词表/权重/读音索引 SHA-256 摘要 |
| [../Resources/Smart/variants.qpv](../Resources/Smart/variants.qpv) | `120,657` B（`QPRDG001`） | 绑定当前模型与词表摘要的零参数合法音节与汉字读音索引 |
| [../Resources/name-scores.json](../Resources/name-scores.json) | JSON 分数表 | 由同一份 `lm.qpc` INT8 模型计算的无上文姓名校准分数 |
| [../Tools/smart.py](../Tools/smart.py) | Python 3 标准库脚本 | 固化上述资源 SHA-256 清单与文件集合强校验 |
| [../Training/weights/qingpin-8m.safetensors](../Training/weights/qingpin-8m.safetensors) | `31,665,848` B（FP32） | 对应的 83 个可续训 FP32 张量（`7,914,574` 参数）及 [../Training/weights/training.json](../Training/weights/training.json) |

---

## 三、关键编译、链接与词库合规红线

1. **严禁将 `Session.m` 改回 `QPRankState` 强符号引用**
   - 在 [../Sources/Session.m](../Sources/Session.m) 中，向 `_rankState` 注入个人词频快照必须保持 `[_rankState respondsToSelector:@selector(setLearnedPhrases:)]` 动态选择器写法，**不得**改为 `[QPRankState class]` 或 `isKindOfClass:`。
   - **原因**：`SessionTests`、`LearningTests`、`PersonalizationTests`、`ProductivityTests` 等独立单元测试只编译 `Session.m` 而不链接 `SmartRanker.o`；直接引用类符号会导致测试二进制链接报错 `Undefined symbol: _OBJC_CLASS_$_QPRankState`。
2. **公开发行包严禁使用 `./build.sh --local`**
   - 独立版执行 `./installer.sh`，商店版执行 `./macOS/build.sh`（仅编译 `Data/*.tsv` 下具备明确开源授权的公开词表，`words.bin` 约 `9.13 MiB`）。
   - 两个渠道统一修改 [版本和构建号](../Resources/Info.plist)。运行 `python3 -m macOS.compare build/ZiZaiInstaller.app "$archive/Products/Applications/ZiZai.app"` 校验两个渠道的外层应用、输入法、架构和公开数据。`archive` 取商店构建打印的归档目录。
   - `--local` 合并了 macOS 系统内置词典，生成的 `words.bin` **仅限用户本机自用，严禁提交入库或打入 Release 安装包公开分发**。
3. **零警告与标准库约束**
   - 所有 C11 / Objective-C / Objective-C++17 源码在 macOS 与 iOS（Simulator + Device）下均须通过 `-Wall -Wextra -Werror` 零警告编译。
   - `Tools/` 下脚本仅允许使用 Python 3 标准库。

---

## 四、版本号与 `README.md` 数据同步指引

1. **版本号升级**
   - 升级正式版本号时，请同步修改 macOS [../Resources/Info.plist](../Resources/Info.plist) 与 iOS 工程生成脚本 [../iOS/gen_xcodeproj.py](../iOS/gen_xcodeproj.py)（及生成的 `QingPinIOS.xcodeproj` / `Info.plist`）中的 `CFBundleShortVersionString` 与 `CFBundleVersion`。
2. **评测表与响应耗时更新参考值**
   - 本次终版相对 `字在 1.3.1` 在 40,715 题（`confirm` 20,352 题 + `fresh` 20,363 题）全部 26 个主项与子项实现 **100% 零退步（`+0.00%` 至 `+7.00%`）**，更新 [../README.md](../README.md) 首页 `confirm`（20,352 题）离线对比表时可直接使用以下实测值：

| 题型 | 题数 | 搜狗 6.25.5 | 百度 6.0.3 | 字在 1.3.1 | **本次新版（精确值 / 一位小数）** |
|---|---:|---:|---:|---:|---:|
| 短词全拼（2–4 字） | 2,000 | 75.4% | 77.5% | 78.5% | **`78.55%`（`78.6%`）** |
| 长句全拼（5–16 字） | 3,000 | 46.4% | 52.0% | 64.6% / 65.1% | **`68.30%`（`68.3%`）** |
| 单字全拼 | 1,000 | 52.4% | 51.2% | 54.0% | **`54.00%`（`54.0%`）** |
| 键盘错拼 | 2,995 | 32.5% | 50.4% | 58.3% | **`59.20%`（`59.2%`）** |
| 易混音 | 2,473 | 1.7% | 25.1% | 57.1% | **`58.35%`（`58.4%`）** |
| 简拼 | 2,942 | 11.7% | 15.2% | 18.6% | **`18.73%`（`18.7%`）** |
| 混拼 | 2,942 | 33.1% | 40.0% | 41.8% | **`42.18%`（`42.2%`）** |
| 后半句单打 | 3,000 | 55.6% | 58.3% | 61.5% | **`61.53%`（`61.5%`）** |

   - **逐键响应延迟**（790 题 / 8,503 次按键同机交替实测）：全按键中位耗时 **`0.86 ms`**（`1.3.1` 同机为 `0.87 ms`，目标 `< 2.0 ms`），末键完成态中位耗时 **`1.03 ms`**（长句末键中位 `3.75 ms ≤ 6.0 ms` 同步预算）。

---

## 五、合入后宿主终端一键验收步骤（对齐 `.github/workflows/ci.yml`）

请在**非沙箱宿主终端**（需要访问 macOS `LaunchServices` 与 Xcode `CoreSimulatorService`）依次运行以下 4 步，全部返回 `0` 即可安全推送与打 Tag：

```sh
# 1. Linux CI 等价可移植性检查（Python 词库/包摘要单元测试 + C11 短词纠错测试）
python3 -m unittest discover -s Tests
python3 -m unittest Training.solo.test_short_words Training.solo.test_short_eval
mkdir -p build && python3 Tools/lexicon.py build/check-words.bin && rm -f build/check-words.bin
clang -std=c11 -ISources -O2 -Wall -Wextra -Werror Tests/ShortEdits.c -o build/short-edits-tests
build/short-edits-tests Resources/short.qps && rm -f build/short-edits-tests

# 2. macOS 默认公开词库版构建、安装器签名校验与全量单元/排序回归测试
./build.sh
python3 Tools/smart.py --check-bundle build/QingPin.app
./Tests/run.sh

# 3. iOS 宿主应用与键盘扩展双架构（Simulator + Device）构建及模拟器集成验证
./iOS/build.sh
./iOS/Tests/run.sh

# 4. Git 空白符与公开仓库脱敏检查（确保无本机绝对路径、真实姓名或内网信息）
git diff --cached --check
```
