# 字在发布前检查清单

用于核对本次准备发布的提交。按实际改动选择平台，记录提交、应用版本、构建号、设备和测试结果。历史评测见[模型演进记录](../Training/MODEL_HISTORY.md)，不要直接沿用到新版本。

## 一、构建输入与暂存区

### 1. 核对关键文件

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

[../Tools/smart.py](../Tools/smart.py) 与 `Training.solo.train8 verify` 对随包模型和派生索引执行字节级 SHA-256 强校验。下表列出当前基线。修改模型时重新生成受影响的派生文件、更新清单并验证。日常发布无需重训或重新导出。

| 文件路径 | 规格 / 格式 | 作用 |
|---|---|---|
| [../Resources/Smart/lm.qpc](../Resources/Smart/lm.qpc) | `8,080,736` B（`QPCAUS10`） | `Zizai-1`（`ModernLMv2-8M`）Full-INT8 原生量化权重（macOS 与 iOS 共享） |
| [../Resources/Smart/model.json](../Resources/Smart/model.json) | JSON 元数据 | 模型代号（`Zizai-1`）、格式、上下文窗口（32 字）与词表/权重/读音索引 SHA-256 摘要 |
| [../Resources/Smart/variants.qpv](../Resources/Smart/variants.qpv) | `120,657` B（`QPRDG001`） | 绑定当前模型与词表摘要的零参数合法音节与汉字读音索引 |
| [../Resources/name-scores.json](../Resources/name-scores.json) | JSON 分数表 | 由同一份 `lm.qpc` INT8 模型计算的无上文姓名校准分数 |
| [../Tools/smart.py](../Tools/smart.py) | Python 3 标准库脚本 | 固化上述资源 SHA-256 清单与文件集合强校验 |
| [../Training/weights/qingpin-8m.safetensors](../Training/weights/qingpin-8m.safetensors) | `31,665,840` B（FP32） | 对应的 83 个可续训 FP32 张量（`7,914,574` 参数）及 [../Training/weights/training.json](../Training/weights/training.json) |

---

## 三、关键编译、链接与词库合规红线

1. **严禁将 `Session.m` 改回 `QPRankState` 强符号引用**
   - 在 [../Sources/Session.m](../Sources/Session.m) 中，向 `_rankState` 注入个人词频快照必须保持 `[_rankState respondsToSelector:@selector(setLearnedPhrases:)]` 动态选择器写法，**不得**改为 `[QPRankState class]` 或 `isKindOfClass:`。
   - **原因**：`SessionTests`、`LearningTests`、`PersonalizationTests`、`ProductivityTests` 等独立单元测试只编译 `Session.m` 而不链接 `SmartRanker.o`；直接引用类符号会导致测试二进制链接报错 `Undefined symbol: _OBJC_CLASS_$_QPRankState`。
2. **公开发行包严禁使用 `./build.sh --local`**
   - 独立版执行 `./installer.sh`，商店版执行 `./macOS/build.sh`（仅编译 `Data/*.tsv` 下具备明确开源授权的公开词表，`words.bin` 约 `9.13 MiB`）。
   - 两个渠道统一修改 [版本和构建号](../Resources/Info.plist)。按下方[双渠道验证步骤](#mac-独立版与商店版)核对两个渠道的外层应用、输入法、架构和公开数据。
   - `--local` 合并了 macOS 系统内置词典，生成的 `words.bin` **仅限用户本机自用，严禁提交入库或打入 Release 安装包公开分发**。
3. **零警告与标准库约束**
   - 所有 C11 / Objective-C / Objective-C++17 源码在 macOS 与 iOS（Simulator + Device）下均须通过 `-Wall -Wextra -Werror` 零警告编译。
   - `Tools/` 下脚本仅允许使用 Python 3 标准库。

---

## 四、版本、签名和发布说明

- **Mac**　独立版与商店宿主共用 [Info.plist](../Resources/Info.plist)。检查安装包、下载链接、版本和构建号一致。从 1.0.9 起，源码构建和下载包内的安装器都使用 `ZiZaiInstaller.app`。
- **iOS**　分别核对 [工程生成器](../iOS/gen_xcodeproj.py)、生成的 Xcode 工程和归档中宿主、扩展的最终版本。命令行覆盖值可能与工程默认值不同。仅发布 Mac 时无需修改 iOS 版本。
- **签名**　`./installer.sh` 生成的是本地签名构建。对外分发前核对正式签名、公证和下载后解压结果。仅验证本地签名不能代替发布包验收。
- **评测**　改动模型、词库或解码器时检查[工程规范](../AGENTS.md)指定的八类题，分别报告新增命中和退步。记录样本、配置及基线。没有本机参考数据时标记为未测。[公开题](../Training/MODEL.md#公开题库实测)和[离线候选回归](../MobileBench/REGRESSION.md)的样本和计分不同。

## 五、本地验证

以下命令从仓库根目录执行。[持续集成](../.github/workflows/ci.yml)和[文档检查](../.github/workflows/docs.yml)各自运行。本地完整 Mac 测试需要图形会话，商店归档和 iOS 测试需要完整 Xcode。

### 提交前

```sh
git status --short
git diff --cached --check
python3 Tools/check_doc_links.py
git diff --cached
```

`git diff --cached --check` 仅检查空白等问题。还要检查实际差异中是否出现个人路径、签名配置、私有语料和设备信息。文档检查只核对相对路径，改过标题时另查章节链接。

### 可移植测试

从仓库根目录执行，依赖 Python 3 和 Clang。Linux 作业也会检查签名配置示例和隐私清单是否入库。

```sh
python3 -m unittest discover -s Tests
python3 -m unittest Training.solo.test_short_words Training.solo.test_short_eval
mkdir -p build
python3 Tools/lexicon.py build/check-words.bin
clang -std=c11 -ISources -O2 -Wall -Wextra -Werror Tests/ShortEdits.c -o build/short-edits-tests
build/short-edits-tests Resources/short.qps
```

### Mac 独立版与商店版

```bash
set -eo pipefail
./Tests/run.sh
python3 Tools/smart.py --check-bundle build/QingPin.app
./macOS/build.sh | tee build/store.log
archive=$(sed -n 's/^Archive: //p' build/store.log)
test -n "$archive"
python3 -m macOS.compare build/ZiZaiInstaller.app "$archive/Products/Applications/ZiZai.app"
```

`./Tests/run.sh` 会重建公开安装器。若修改网页输入，另按[输入恢复记录](INPUT_RECOVERY.md)复测实际浏览器的首页、已有对话和划词浮窗。区分模拟客户端、WebKit 和实机反馈。

### iOS

```sh
./iOS/build.sh
./iOS/Tests/run.sh
```

[真机步骤](../iOS/README.md#构建与真机安装)须使用签名构建。分开记录模拟器、iPhone 和 iPad 的候选、上屏、切换及设置同步结果。
