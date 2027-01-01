<img src="docs/icon.png" alt="字在输入法图标" width="84" height="84">

# 字在输入法

字在是一款适用于 Mac、iPhone 和 iPad 的简体拼音输入法。查词、整句选词、纠错和个人词频学习都在设备上完成。日常使用不需要联网，也不需要自己训练模型。

**[下载 Mac 1.0.10（52）](https://github.com/dowellhz/pinyin/releases/download/v1.0.10-r2/QingPin-Installer-1.0.10-52-universal.zip)** · [Mac 使用指南](docs/MAC_GUIDE.md) · [更新与已知限制](docs/MAC_NEXT.md) · [iPhone 和 iPad 启用方法](iOS/README.md#启用键盘) · [文档目录](docs/README.md) · [版本记录](https://github.com/dowellhz/pinyin/releases)

![字在输入法候选栏预览（整句全拼、简混拼与分号快捷输入）](docs/preview.png)

[深色预览](docs/preview-dark.png) · [常用操作](#mac-常用操作) · [拼音怎样变成汉字](#拼音怎样变成汉字) · [离线评测](#离线准确率对比) · [模型训练](Training/README.md) · [源码构建](#本地构建与测试)

## 快速安装

**Mac 独立版**支持 Apple 芯片和 Intel Mac，最低 macOS 13.0。智能选词和模型纠错需要 macOS 13.4 或更高版本。

1. [下载 QingPin-Installer-1.0.10-52-universal.zip](https://github.com/dowellhz/pinyin/releases/download/v1.0.10-r2/QingPin-Installer-1.0.10-52-universal.zip) 并解压（已通过 Apple Developer ID 签名与公证）。
2. 双击 **ZiZaiInstaller.app**（访达可能显示「安装字在」），点击「安装」（已有旧版时自动提示「更新」并保留全部个人词库与学习记录）。
3. 在系统菜单栏输入法列表中选择「字在输入法」，输入 `nhsj` 按空格即可上屏「你好世界」。

如果菜单栏没有出现字在，打开「系统设置 → 键盘 → 文字输入 → 编辑 → ＋ → 简体中文」，添加「字在输入法」。升级后列表仍未刷新时，保存工作后注销并重新登录。

- **覆盖更新**　1.0.10（构建 52）可覆盖安装早期独立版，包括 1.4.0 和原 1.0.10。若已安装 1.0.10，请在设置左下角核对构建号。个人词库和设置会保留。商店版与独立版的数据各自保存。
- **从源码安装**　公开版运行 `./installer.sh`，双击生成的 `build/ZiZaiInstaller.app`。仅供本机使用的扩充版可双击 [InstallZiZai.command](Installer/InstallZiZai.command)，脚本会安装到个人资源库并尝试注册输入源。
- **卸载独立版**　切换到其他输入法，在系统设置中移除字在，将 `~/Library/Input Methods/QingPin.app` 移入废纸篓并重新登录。个人数据另存于 `~/Library/Application Support/QingPin/`，可按需备份。

**iPhone 和 iPad**　安装并打开字在 App 后，在系统设置添加键盘，再用地球键切换。无需开启「允许完全访问」。[查看启用、学习设置和真机构建步骤](iOS/README.md)

## Mac 常用操作

| 想做什么 | 怎么操作 |
|---|---|
| 开始打字 | 试试 `nihaoshijie`、`nhsj` 或 `nihaosj`。按空格确认高亮项，按数字选当前行的候选，回车保留原字母 |
| 翻页和改字 | 多页候选时按句号向后翻页，逗号返回上一页，在第一页按逗号可确认候选并输入逗号。按 Tab 逐字选词，Shift + Tab 修改整句中的单字。[查看按键说明](docs/MAC_GUIDE.md#拼音翻页与改字) |
| 中文模式下输入网址 | 全拼输入 `mail.` 翻页后仍可选中文，继续打完 `mail.example.com` 后按空格确认。按回车可保留带点原文。[详细说明](docs/MAC_GUIDE.md#逗号句号和网址输入) |
| 切换语言和打开设置 | 空闲时轻点 Shift 切换中英文。点菜单栏的「中。」「中.」或「英」，选择「字在设置…」 |
| 加词和导入词库 | 在「词库 → 扩展词库」新增词条或导入 TXT、CSV、TSV。拼音和权重可以留空。[示例 CSV](docs/vocabulary.csv) · [导入说明](docs/MAC_GUIDE.md#导入个人词库) |
| 保存常用回复 | 在「快捷短语」设置缩写，如 `hf`。输入 `;hf` 调出回复 |
| 网页选词没有上屏 | 候选仍在时等光标恢复，再按一次选词键。[常见情况](docs/MAC_GUIDE.md#网页输入遇到问题) · [1.0.10 已知限制](docs/MAC_NEXT.md) |

**学习和隐私**　智能排序可以利用字在刚上屏的中文，评分最多取最近 32 字。Mac 的本机学习可以暂停或清空。剪贴板历史是独立功能，默认关闭，开启后最多在内存中保留 12 条纯文本。[学习设置](docs/MAC_GUIDE.md#学习快捷短语与工具) · [备份范围](docs/MAC_GUIDE.md#换机或恢复)

## 拼音怎样变成汉字

输入 `bianyi`，词库能找到「编译」「变异」「便衣」。哪一个排第一？**词库**按读音找字词，**8M 离线模型**结合上文比较不同说法，**用户导入的词库**可以让指定的词优先出现。

![从拼音到上屏。上文为「病毒发生了」时首选「变异」，为「这段代码还没有」时首选「编译」。Mac 单独导入「便衣」后优先显示它。用户选词后，剩余拼音继续查词，全部选完再上屏。](docs/pinyin-flow.svg)

[放大看图](docs/pinyin-flow.svg) · [对照源码看每一步](docs/ARCHITECTURE_MAP.md#一次选词经过哪些步骤) · [导入个人词库](docs/MAC_GUIDE.md#导入个人词库)

在 Mac 上试试导入一行 CSV `便衣,bian yi,`，末尾的权重留空。启用该组后，输全拼 `bianyi` 或简拼 `by` 都能找到「便衣」。停用分组后，`bianyi` 的基础首选恢复为「编译」。导入和停用分组都不改动模型。

**扩展词如何排序**　如果「编译」和「变异」都是用户词，且权重并列最高，模型可以根据上文在两者中选词。只有一个词排在最高位时仍跳过模型。个人词频和手动置顶也会影响最终顺序。

图中示例使用公开词库和临时导入数据回放，未叠加个人学习。关闭智能选词时仍能查词，模型来不及算完时先显示已有候选。

## 离线准确率对比

### 1.0.9 的公开题库复测

用调整纠错排序后的 Mac 源码、公开词库和随包模型，在相同题目上比较两种模式。首选命中要求第一个候选等于目标文字且覆盖全部按键。

| 公开题库 | 基础模式首选 | 智能模式首选 | 新增命中 / 退步 |
|---|---:|---:|---:|
| 开发集 800 题 | 553 | 688（86.00%） | 145 / 10 |
| 留出集 200 题 | 142 | 175（87.50%） | 34 / 1 |

智能模式合计命中 **863 / 1,000**。与 `34d0146` 的智能模式相比，开发集拼音纠错首选从 70 提升到 75 道，留出集首选不变。智能模式等待完整排序，无法据此推断实际按键延迟。题目已公开并多次使用。[分组结果与复现命令](Training/MODEL.md#公开题库实测)

### 历史版本与搜狗、百度的对照

以下对照使用另一套题和不同的计分方式。没有用 1.0.9 重测三款输入法，不能把下表与上面的 1,000 题结果直接比较。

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

## 离线模型与训练

Mac 和 iOS 共享一份约 8.08 MB 的 8 层字级语言模型（`ModernLMv2-8M`，格式 `QPCAUS10`）。模型既能为同音词打分，也能在拼长句时比较多种分词和组词方式。[查看查词与重排设计](docs/DESIGN.md)

[从已有权重运行示例](Training/MODEL.md#从已有模型开始) · [历代模型对照](Training/MODEL_HISTORY.md) · [训练数据与验证方法](Training/CORPUS.md) · [重训结果与曲线](Training/README.md) · [模型结构](Training/MODERN_8M.md)

## 项目结构与源码构建

### 目录结构

| 目录 | 用途 |
|---|---|
| [Sources/](Sources) | 两端共享的查词、会话、推理和学习代码，以及 Mac 专用的输入控制器与候选窗 |
| [Resources/](Resources) | 应用配置与随包离线模型资源（`Smart/lm.qpc`、`Smart/variants.qpv`、`pairs.qpl`、`short.qps`、`name-scores.json`） |
| [Data/](Data) | 公开中文词表源文件（MIT 宽松词表、THUOCL 专业词、口语与网络词、地名姓氏）及许可说明 |
| [Tools/](Tools) | 离线词库编译器（[lexicon.py](Tools/lexicon.py)）、资源摘要校验（[smart.py](Tools/smart.py)）、图标生成与命令行查词工具 |
| [Installer/](Installer) | 图形安装器 **ZiZaiInstaller.app** 源码、[InstallZiZai.command](Installer/InstallZiZai.command) 一键构建脚本与 `.pkg` 打包配置 |
| [macOS/](macOS) | Mac 商店版宿主、工程生成与双渠道资源核对 |
| [iOS/](iOS) | iPhone / iPad 原生风 26 键与九宫格离线拼音键盘扩展与宿主应用（复用同一套查词与 8M 语言模型，详见 [iOS/README.md](iOS/README.md)） |
| [Tests/](Tests) | C11、Objective-C/C++、Swift 与 Python 自动化单元测试及逐键排序回归用例 |
| [Training/](Training) | `ModernLMv2-8M` 训练、量化导出、索引生成与研究复现代码 |
| [MobileBench/](MobileBench) | 逐键延迟回放探针（`replay.m` / `probe.m`）与独立键盘评测套件 |
| [docs/](docs) | [按任务浏览文档](docs/README.md)，包括使用、排障、工程结构和评测 |

### 本地构建与测试

在仓库根目录运行。Mac 独立版需要 Xcode Command Line Tools 和 Python 3.9+，构建脚本只用标准库。商店版和 iOS 工程需要完整 Xcode。先执行第一组，其他命令按需选择。

```sh
./build.sh                            # 构建默认公开词库版 build/QingPin.app（116,507 条基础字词，索引 9.13 MiB）
python3 Tools/smart.py --check-bundle build/QingPin.app
build/QingPin.app/Contents/MacOS/QingPin --check
```

```sh
./build.sh --local                    # 合并系统词典及能读取的本机细胞词库，仅供本人使用
./build.sh --local 自定义.tsv            # 追加自定义三列 TSV 词表（格式见 Data/phrases.tsv）
./installer.sh                        # 重新构建公开词库版及图形安装器 build/ZiZaiInstaller.app
./macOS/build.sh                      # 生成 Mac App Store 本地验证归档
./Tests/run.sh                        # 运行 Mac 测试和逐键排序回归，需图形会话
```

两个 Mac 渠道共用 [版本配置](Resources/Info.plist) 和 [资源构建脚本](macOS/resources.py)。本机扩充版和自定义词库版输出在 `build/local/QingPin.app`，仅限本人使用。公开安装器始终从公开词表重新构建。

> 调试提示：手动拉起输入法进程请执行 `open -g "$HOME/Library/Input Methods/QingPin.app"`（勿加 `-j`）。

---

## 开源许可与致谢

项目代码采用 [MIT 许可](LICENSE)。各上游公开词典与语料组件的独立授权（`pypinyin`/`pinyin-data` MIT、`phrase-pinyin-data` MIT、`jieba` MIT、THUOCL MIT、LCCC MIT、FineWeb-2 ODC-BY 1.0）详见 [Data/NOTICE.md](Data/NOTICE.md) 与 [Resources/Smart/NOTICE](Resources/Smart/NOTICE)。架构设计与开源输入法实现对照见 [docs/DESIGN.md](docs/DESIGN.md)。
