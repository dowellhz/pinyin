# 轻拼开发交接

更新于 2026-12-25 23:32（北京时间）。**单模型纠错与简写简化版 v0.9.3（构建 16.4）已安装到本机并发布至 GitHub。** 当前没有待完成的训练、评测、公证或上传任务。

## 当前已交付版本

| 项目 | 状态 |
|---|---|
| GitHub | [轻拼 v0.9.3](https://github.com/dowellhz/pinyin/releases/tag/v0.9.3) 已标为 Latest，构建号 **16.4** |
| 发布源码 | 标签 `v0.9.3` 指向 [1b00bbd](https://github.com/dowellhz/pinyin/commit/1b00bbd0af7823773c0c4a10c85ca8e3f5c51cd1) |
| 安装包 | [QingPin-Installer-0.9.3-arm64.zip](https://github.com/dowellhz/pinyin/releases/download/v0.9.3/QingPin-Installer-0.9.3-arm64.zip)，Apple Silicon，macOS 13 起。智能选词和模型纠错需要 macOS 13.4 起 |
| 验证 | 安装器与输入法均已签名、通过 Apple 公证并装订票据。从 GitHub 下载后比对文件、验证 Gatekeeper、初装、升级、旧进程退出、候选窗和纠错开关，均通过 |
| 本机 | `~/Library/Input Methods/QingPin.app` 显示 **0.9.3（16.4）**，使用扩充词库。公开版显示 **0.9.3（16.4）**，使用精简词库。两边使用同一个 8M 中文模型与纯读音索引 |

**本机已升级为单模型 16.4 版本。** 用公开安装包覆盖这台 Mac 会换成精简词库。其他 Mac 解压后双击「安装轻拼.app」，在「拼」菜单确认「智能选词」和「拼音纠错」已开启。可试 `woxiangcifan` →「我想吃饭」、`woxiangchifna` →「我想吃饭」或 `jintiantqhenhao` →「今天天气很好」。切换到英文后直接输入字母和数字。

ZIP 的 SHA-256 为 `3328fd86dd429886ad30168897db249e551af576722d51010f5493f005d1413a`。从发布页下载 ZIP 和 [SHA256SUMS.txt](https://github.com/dowellhz/pinyin/releases/download/v0.9.3/SHA256SUMS.txt)，放在同一目录，在该目录中运行以下命令。

```sh
shasum -a 256 -c SHA256SUMS.txt
```

## 单模型纠错与选词结构

1. [Engine.m](Sources/Engine.m) 查全拼、简拼、混拼和短词索引，生成基础候选，并提供共享候选抽取函数 `QPCompleteCandidates`（与 [Training/variants/pool.m](Training/variants/pool.m) 共用）及无分配全拼最短路代价 `fullPathCost:length:`。基础纠错（近音、键盘、短词编辑）统一经 `insertRepair` 去重并正确消费尾字母。关闭智能选词时，基础纠错仍可用。
2. [SmartRanker.mm](Sources/SmartRanker.mm) 先结合上文给普通候选排序；上文已明确区分同音词时保留上文结果。其余 3 到 40 位小写字母不再经过第二个神经网络：[VariantChannel.hpp](Sources/VariantChannel.hpp) 仅加载 120,657 字节的纯汉字读音索引 `QPRDG001`（421 个合法音节与多音字映射，0 模型参数）；[VariantRanker.hpp](Sources/VariantRanker.hpp) 用 64 位双向音节可达掩码和键盘邻键规则确定性提出单次编辑拼写，经词库最短路代价初筛后（合法全拼若已为高频直匹配整词则直接跳过，仅放行代价更优或接近的少量候选），连同 [VariantSearch.hpp](Sources/VariantSearch.hpp) 的确定性音节动态规划＋受读音约束束搜索结果，统一交由**同一个 7,905,280 参数中文 8M 模型**结合当前上文比较。
3. [Session.m](Sources/Session.m) 应用个人排序，手动置顶优先。常规排序同步等待上限 6 毫秒；若候选栏仍属于当前输入，60 毫秒内可补一次更新。继续打字、移动选择、提交或切换客户端会使旧结果失效。
4. **实际随包的模型**仅保留 7,905,280 参数的中文 8M（移除了 0.9.2 中 66,752 参数的卷积按键模型权重）。从 `pypinyin 0.55.0` 重新导出的 `variants.qpv`（`QPRDG001`，SHA-256 `8455acacddc26223db345b146370062f9e38b4a1a3f7d5dace8a08e30d089c32`）与公证包逐字节一致。复现方法见 [Training/variants/README.md](Training/variants/README.md)。

## 已测准确率（20,352 题主测基准）

公开版对照使用各版本自己的精简词库，空白上文、无个人记录，等待排序完成后按候选文字完全一致计分。右侧附本机扩充词库与搜狗（6.25.5）、百度（6.0.3）同题离线对照，不能作为公开版成绩。

| 类型 | 题数 | 0.9.1 精简 | 0.9.2 精简(双模型) | **0.9.3 精简(单模型)** | 本机 16.3(双模型) | **本机 16.4(单模型)** | 搜狗离线 | 百度离线 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 键盘错拼 | 2,995 | 507 | 1,289 | **1,401** | 1,329 | **1,462** | 973 | 1,510 |
| 易混音 | 2,473 | 354 | 942 | **1,161** | 976 | **1,232** | 42 | 621 |
| 简拼 | 2,942 | 411 | 481 | **479** | 481 | **479** | 345 | 446 |
| 混拼 | 2,942 | 871 | 1,051 | **1,089** | 1,054 | **1,092** | 975 | 1,178 |
| 多字全拼 | 5,000 | 3,102 | 3,108 | **3,108** | 3,341 | **3,338** | 2,901 | 3,111 |
| 单字全拼 | 1,000 | 536 | 536 | **536** | 536 | **536** | 524 | 512 |
| 后半段单独输入 | 3,000 | 1,793 | 1,792 | **1,782** | 1,813 | **1,802** | 1,669 | 1,748 |

收紧合法全拼词库门限后，本机 16.4 在 17,761 种测试拼写上的中位数耗时为 1.53 ms、P95 为 7.63 ms（与 16.3 的 7.48 ms 基本持平）。详细公开版结果与三方测试方法见 [README](README.md#离线准确率对比)。

## 本机材料与备份

- 本机开发升级保留最近一份已核验回退备份，当前回退备份为 **16.3**，目录记录在 `build/release/0.9.3/local/backup-path.txt` 及 `~/Library/Application Support/QingPin/BackupPolicy.json`。
- `build/release/0.9.3/` 保存了 0.9.3 的干净发布副本、公证日志 `notary.log`、GitHub 发布记录 `gh-release.json` 和下载复验日志 `download-verified.log`。
- `build/qp-train/short.bf5nkFRR/assessment16/page/official/train19/simplify24/v25/eval/` 保存了 58,121 条内部固定对照评测与 91,178 条搜狗/百度三方盲测对照（`peers/peer_comparison.json`）。
- 工作树中仍保留开发机原有的 `AccuracyBench/`、`Experiments/MiniIME/`、`Tools/retain_backup.swift` 及 `Training/solo/` 下未提交的本地研究文件，切勿整树清理或误提交。
