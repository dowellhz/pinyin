<img src="docs/icon.png" alt="字在输入法图标" width="84" height="84">

# 字在输入法

原生 macOS 与 iOS 简体拼音输入法（简称「字在」）。拼音匹配、8M 语言模型智能整句、错拼与简混拼纠错、个人词库学习全部在**本机离线完成**。支持轻点 **Shift** 切换中英文、中英混输与自定义扩展词库。

> **系统要求**：Apple 芯片或 Intel Mac，macOS 13.0 及以上（智能选词与模型纠错需 macOS 13.4 起） · [下载最新公证安装包](https://github.com/dowellhz/pinyin/releases/latest) · [版本更新记录](https://github.com/dowellhz/pinyin/releases)

![字在输入法候选栏预览（整句全拼、简混拼与分号快捷输入）](docs/preview.png)

[离线准确率](#一离线准确率对比) · [快速安装](#二快速安装) · [功能与快捷键](#三核心功能与操作速查) · [离线 8M 模型](#四离线-8m-语言模型) · [目录与源码构建](#五项目结构与源码构建) · [深色预览](docs/preview-dark.png)

---

## 一、离线准确率对比

**字在 Mac 1.0（构建 26）** 在 20,352 道离线测试题中首选命中 11,014 道（54.1%）。其中，5,000 道 2–16 字全拼题命中 **3,620 道（72.4%）**。

| 题型 | 题数 | 搜狗 6.25.5 | 百度 6.0.3 | 字在 1.0 |
|---|---:|---:|---:|---:|
| 短词全拼（2–4 字） | 2,000 | 75.4% | 77.5% | 78.6% |
| 长句全拼（5–16 字） | 3,000 | 46.4% | 52.0% | 68.3% |
| 单字全拼 | 1,000 | 52.4% | 51.2% | 54.0% |
| 键盘错拼 | 2,995 | 32.5% | 50.4% | 59.2% |
| 易混音 | 2,473 | 1.7% | 25.1% | 58.4% |
| 简拼 | 2,942 | 11.7% | 15.2% | 18.7% |
| 混拼 | 2,942 | 33.1% | 40.0% | 42.2% |
| 后半句单打 | 3,000 | 55.6% | 58.3% | 61.5% |
| **全部题目** | **20,352** | **36.5%** | **44.8%** | **54.1%** |

逐键回放时，字在 1.0 的引擎处理单次按键的中位耗时为 **0.94 ms**，第 95 百分位为 **9.12 ms**。计时不含系统输入法通信、候选窗绘制和应用上屏。

<details>
<summary>查看测试环境、题库与计分方法</summary>

- 2026 年 12 月 30 日在同一台 Apple M2 Mac（macOS 26.7.3）上复测三款输入法。字在使用 [v1.0 源码](https://github.com/dowellhz/pinyin/tree/v1.0) 编译评测程序，加载[官网独立版](https://github.com/dowellhz/pinyin/releases/tag/v1.0)的公开词库和 8M 模型。对照版本为搜狗 6.25.5.12049 和百度 6.0.3.66。三款引擎均在空白配置下离线查询，不使用个人词频和前文。
- 题库取自 LCCC-base 日常对话和 FineWeb-2 中文网页。前两行合计 5,000 道全拼题，两种来源各 2,500 道。后半句单独输入，不提供前半句。部分题目由同一条原文变换拼音生成。总准确率按题数加权，受题型占比影响。仓库不分发原始评测文本或第三方输入法。
- 20,352 道题共含 17,761 种拼音，每轮对每种拼音只查询一次，按题分别计分。首选文字经 Unicode NFC 规范化后与目标完全一致才算命中。其他合理同音词也按未命中计。字在等待完整拼音排序结束后取首选，实际逐键输入时结果可能不同。调换查询顺序复测字在，各题型的首选、前三和前八命中数均与首轮一致。
- [逐键回放](MobileBench/replay.m)从八类题中各抽取 100 道，连续回放三轮。每轮前 10 道用于预热，统计其余 790 道的 8,503 次按键，三轮合并计算中位数和第 95 百分位。回放不插入额外按键间隔。

</details>

---

## 二、快速安装

官网独立版 **Mac 1.0.1（构建 27）** 可直接覆盖更新独立版 1.0 和此前的 1.4.0，保留个人词库和设置。商店版与独立版各自保存个人词库和设置。

1. 前往 [GitHub Releases 最新版](https://github.com/dowellhz/pinyin/releases/latest)，下载 `QingPin-Installer-*-universal.zip` 并解压（已通过 Apple Developer ID 签名与公证）。
2. 双击 **安装字在.app**，点击「安装」（已有旧版时自动提示「更新」并保留全部个人词库与学习记录）。
3. 在系统菜单栏输入法列表中选择「字在输入法」，输入 `nhsj` 按空格即可上屏「你好世界」。

- **首次启用**：若菜单栏未出现「字在输入法」，可在「系统设置 → 键盘 → 文字输入 → 编辑 → ＋ → 简体中文」中添加；升级后若列表未刷新，注销重新登录即可。
- **源码本地安装**：克隆仓库后可双击 [Installer/安装字在.command](Installer/安装字在.command)（自动按 `--local` 构建本机扩充版并注册），或执行 `./installer.sh` 构建公开版。
- **卸载**：切换到其他输入法，在系统设置中移除「字在输入法」，将 `~/Library/Input Methods/QingPin.app` 移入废纸篓并重新登录（个人词库位于 `~/Library/Application Support/QingPin/`，可按需保留或删除）。

---

## 三、核心功能与操作速查

### 1. 拼音输入、简混拼与整句改字

| 按键 / 输入示例 | 作用 |
|---|---|
| `nihaoshijie` / `nhsj` / `nihaosj` | 支持整句全拼、首字母简拼、任意位置混拼（如 `sjku` →「数据库」、`qbwjcyx` →「请帮我检查一下」） |
| `空格` / `数字 1–8` / `鼠标点击` | 上屏高亮词或指定序号词；长句首格保留整句，后七格提供开头短词与单字供分段确认 |
| `↓` / `↑` / `-` `=` / `←` `→` | 按 **↓** 展开三行（最多 24 个候选），`-` `=` 翻页，`←` `→` 移动高亮，`Esc` 收起或取消 |
| `Shift + Tab`（整句改字） | 多字全拼上屏前按 **Shift + Tab**，用左右键定位任意字位，按 `1–8` 替换单字后空格确认整句 |
| `Tab`（逐字选词） / `;xm`（姓名模式） | 全拼后按 **Tab** 逐字选名（退格重选上一字）；输入 `;xmouyangzihao` 进入姓名专用排序模式 |
| `'` / `v` / `回车` / `中文标点` | 单引号分隔音节（`xi'an`），`v` 代替 `ü`（`nv'er`），回车上屏原字母，未用于翻页的标点键确认候选并输出中文标点 |

**Mac 1.0.1** 默认使用「搜狗习惯」。普通拼音有多行候选时，按 `,` 或 `[` 翻到上一页，按 `.` 或 `]` 翻到下一页。首次按 `↓` 就选中下一行，接着按 `2` 可选第 10 项。要打逗号或句号，先选词再按标点。只有一行候选时可直接按标点。

在输入法菜单的 **候选翻页 → 字在原操作** 可恢复原键位，也可以单独开关各组按键。`Shift + Tab` 和 `Tab` 翻页默认关闭，保留整句改字和逐字选词。

![逐字选姓名和模糊音纠错](docs/typing.png)

### 2. 智能选词、上屏历史与拼音纠错

- **前文语境消歧**：自动结合同一输入框最近确认的 **32 个中文字符**给候选打分（内存最多暂存 64 字，仅核对光标位置，绝不读取文档正文或剪贴板；空闲 15 秒、切窗口、移动光标或进入安全输入时自动清空；兼容 Terminal、iTerm2、Warp、Ghostty）。
  - 例：输入「病毒发生了」后再打 `bianyi` 首选 **「变异」**；输入「这段代码」后再打 `bianyi` 首选 **「编译」**；输入「请帮我」后再打 `jcyx` 首选 **「检查一下」**。
- **单模型拼音纠错**（可在菜单「拼音纠错」开关）：
  - **易混音双向纠正**：支持 `z/zh`、`c/ch`、`s/sh`、`an/ang`、`en/eng`、`in/ing`、`n/l`、`r/l`、`f/h` 及 `ign/agn/egn/ogn`（如 `woxiangcifan` →「我想吃饭」、`sijie` →「世界」）。
  - **键盘误触纠正**：支持漏键、多键、邻键误触与相邻换位（如 `woxiangchifna` →「我想吃饭」、`jintiantiannqihenhao` →「今天天气很好」）。

### 3. 中英文切换与混输

- **轻点 Shift 切换**：无未确认拼音时单独按下左/右 **Shift**（500 ms 内松开）切换内部中英文模式，光标旁短暂提示「中 / 英」，不影响按住 Shift 输入大写或快捷键。
- **中英混输与英文直输**：中文模式下支持英文补全与混输（`gith` → `GitHub`、`wozaiyongclaude` →「我在用Claude」）；英文模式下所有按键原样直输。
- **按应用记忆模式**（菜单可选开启）：开启后终端、VS Code、Xcode 等默认英文，其余应用默认中文，并支持按应用单独记忆偏好。

![中文模式下的英文候选和中英混输](docs/english.png)

### 4. 本机学习、扩展词库与快捷短语

- **本机自学习与候选管理**：本地 SQLite（`~/Library/Application Support/QingPin/learned.sqlite3`）按拼写、应用与前词记录常用搭配；**右键点击候选词**可直接「置顶 / 降低排序 / 恢复默认 / 删除记录」；菜单支持随时暂停学习或清空词库，也可开启 **下一词联想**（上屏后按 `Tab` 接受建议）。
- **独立扩展词库**：菜单点击「编辑扩展词库…」（`vocabulary.tsv`，每行 `词语<Tab>分音节拼音<Tab>权重`，最多 4,096 条），保存后点「重新加载扩展词库」即刻生效，支持全拼与简拼，升级不丢失。
- **分号快捷输入**（空闲时按 `;` 查看，`;;` 输出「；」）：`;dy` 常用短语（可编辑 `phrases.txt`）、`;rq` 日期、`;sj` 时间、`;jt` 剪贴板历史（默认关闭，开启后仅在内存保留最近 12 条纯文本，自动跳过安全输入与保密标记）。

---

## 四、离线 8M 语言模型

源码内置单文件 `8.08 MB` 的现代字级因果 Transformer（`ModernLMv2-8M` / `QPCAUS10`，`7,914,574` 参数，8 层、GQA 8/2、半切分 RoPE、SwiGLU、首层 Value 残差与逐头门控、32 字上文窗口），配合 `0.99 MB` 汉字二元搭配表、`2.18 MB` 短词索引与 `0.12 MB` 零参数读音索引，统一负责同音消歧、整句跨词切分、错拼修复与简混拼束搜索，无需联网或外部推理引擎。

| 文档 | 说明 |
|---|---|
| [Training/MODEL_HISTORY.md](Training/MODEL_HISTORY.md) | **十二代模型演进通俗记录**：从初代实验到 `ModernLMv2-8M`（`QPCAUS10`）的痛点、试错取舍、16M 对照与实测数据 |
| [Training/TRAINING_LESSONS.md](Training/TRAINING_LESSONS.md) | **`ModernLMv2-8M` 训练与协同教训**：INT4 vs INT8 取舍、16M 跨尺度蒸馏、`<bos>` 后半句根因训练与防误纠经验 |
| [Training/MODERN_8M.md](Training/MODERN_8M.md) | **新一代 8M 架构与缩放律**：`QPCAUS06` / `QPCAUS10` 结构、四阶段训练方法与 12 组超参数缩放律定量实验 |
| [Training/MODEL.md](Training/MODEL.md) | **随包权重、版本演进与实操指南**：FP32 / INT8 文件清单、SHA-256 校验、本地 CPU 续训与原生量化导出 |
| [Training/README.md](Training/README.md) | **训练目录总览**：短词索引（[SHORT_WORDS.md](Training/solo/SHORT_WORDS.md)）、读音索引（[variants/README.md](Training/variants/README.md)）与代码分层索引 |

---

## 五、项目结构与源码构建

### 目录结构

| 目录 | 用途 |
|---|---|
| [Sources/](Sources) | macOS `InputMethodKit` 输入法核心源码（词库解码、Accelerate 原生推理、整句与纠错搜索、学习与候选栏 UI） |
| [Resources/](Resources) | 应用配置与随包离线模型资源（`Smart/lm.qpc`、`Smart/variants.qpv`、`pairs.qpl`、`short.qps`、`name-scores.json`） |
| [Data/](Data) | 公开中文词表源文件（MIT 宽松词表、THUOCL 专业词、口语与网络词、地名姓氏）及许可说明 |
| [Tools/](Tools) | 离线词库编译器（[lexicon.py](Tools/lexicon.py)）、资源摘要校验（[smart.py](Tools/smart.py)）、图标生成与命令行查词工具 |
| [Installer/](Installer) | 图形安装器 **安装字在.app** 源码、[安装字在.command](Installer/安装字在.command) 一键构建脚本与 `.pkg` 打包配置 |
| [iOS/](iOS) | iPhone / iPad 原生风 26 键与九宫格离线拼音键盘扩展与宿主应用（复用同一套查词与 8M 语言模型，详见 [iOS/README.md](iOS/README.md)） |
| [Tests/](Tests) | C11、Objective-C/C++、Swift 与 Python 自动化单元测试及逐键排序回归用例 |
| [Training/](Training) | `ModernLM-8M` 训练、量化导出、索引生成与研究复现代码 |
| [MobileBench/](MobileBench) | 逐键延迟回放探针（`replay.m` / `probe.m`）与独立键盘评测套件 |
| [docs/](docs) | [系统架构设计与开源实现对照（DESIGN.md）](docs/DESIGN.md) 及界面截图 |

### 本地构建与测试

需 Apple Silicon Mac、Xcode Command Line Tools 与 Python 3.9+（构建期仅用标准库编译词表与校验 SHA-256，运行时无需 Python）：

```sh
./build.sh                            # 构建默认精简词库版 build/QingPin.app（116,507 条基础字词，索引 9.13 MiB）
./build.sh --local                    # 构建本机扩充版（结合 macOS 系统简体词典，仅限本机自用，请勿分发）
./build.sh --local 自定义.tsv            # 追加自定义三列 TSV 词表（格式见 Data/phrases.tsv）
./installer.sh                        # 重新构建公开词库版及图形安装器 build/安装字在.app
./macOS/build.sh                      # 生成 Mac App Store 本地验证归档
./Tests/run.sh                        # 运行全套单元测试与逐键排序回归
build/QingPin.app/Contents/MacOS/QingPin --check
```

两个 Mac 渠道共用 [版本配置](Resources/Info.plist) 和 [资源构建脚本](macOS/resources.py)。本机扩充版和自定义词库版输出在 `build/local/QingPin.app`，仅限本人使用。公开安装器始终从公开词表重新构建。

> 调试提示：手动拉起输入法进程请执行 `open -g "$HOME/Library/Input Methods/QingPin.app"`（勿加 `-j`）。

---

## 六、开源许可与致谢

本项目随附的词表索引与整体分发遵循 [MIT 许可](LICENSE)。各上游公开词典与语料组件的独立授权（`pypinyin`/`pinyin-data` MIT、`phrase-pinyin-data` MIT、`jieba` MIT、THUOCL MIT、LCCC MIT、FineWeb-2 ODC-BY 1.0）详见 [Data/NOTICE.md](Data/NOTICE.md) 与 [Resources/Smart/NOTICE](Resources/Smart/NOTICE)。架构设计与开源输入法实现对照见 [docs/DESIGN.md](docs/DESIGN.md)。
