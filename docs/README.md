# 字在文档目录

[返回项目首页](../README.md) · [Mac 使用指南](MAC_GUIDE.md) · [iPhone 和 iPad](../iOS/README.md) · [模型实验](../Training/README.md)

## 安装、使用和排障

| 要做什么 | 先看哪里 |
|---|---|
| 在 Mac 安装或覆盖旧版 | [下载和安装](../README.md#快速安装)。1.1.0（53）解压后打开 `ZiZaiInstaller.app` |
| 设置翻页、双拼、加词和常用回复 | [Mac 使用指南](MAC_GUIDE.md) · [词库模板](vocabulary.csv) · [换机和恢复](MAC_GUIDE.md#换机或恢复) |
| 设置手机键盘，确认学习和清空方式 | [启用键盘](../iOS/README.md#启用键盘) · [设置和学习数据](../iOS/README.md#设置和学习数据) |
| 网页候选消失、按空格没有写入 | [先按现象排查](MAC_GUIDE.md#网页输入遇到问题) · [连续输入与切框的判断依据](INPUT_RECOVERY.md) |
| 了解某个版本修了什么 | [Mac 更新与测试记录](MAC_NEXT.md) · [1.0.4 网页输入的历史复盘](MAC_WEB_COMPOSITION_REVIEW.md) |

## 开发与发布

1. 从[源码构建](../README.md#本地构建与测试)，在修改前阅读[工程规范](../AGENTS.md)与[工程索引](ARCHITECTURE_MAP.md)。
2. 从[拼音转汉字结构图](../README.md#拼音怎样变成汉字)跟踪[一次选词的代码路径](ARCHITECTURE_MAP.md#一次选词经过哪些步骤)。深入阅读[查词与候选重排](DESIGN.md)、[网页输入测试](INPUT_RECOVERY.md)或 [iOS 工程](../iOS/README.md#构建与真机安装)。
3. 合入前检查[发布清单](RELEASE_MERGE_CHECKLIST.md)和[词库来源](../Data/NOTICE.md)。
4. [1.1.0 发布后代码审查](CODE_REVIEW_1_1_0.md)记录首键延迟、个人学习、iOS 内存保护与候选质量实测。历史记录见 [1.0.8 工程复核](ARCHITECTURE_AND_STANDARDS_REVIEW.md)。

## 怎样读评测数字

| 问题 | 评测方式 | 能说明什么 |
|---|---|---|
| 已有权重能否得到同一模型 | [CPU 导出和验证](../Training/MODEL.md#从已有模型开始) | 比较模型文件摘要，不涉及浏览器 |
| 输入相同拼音能否选对词 | [公开 1,000 题](../Training/MODEL.md#公开题库实测) | 按候选全文及消耗的按键数判分，开发集 800 题、留出集 200 题 |
| 不带上文时，候选文字是否一致 | [离线回归](../MobileBench/REGRESSION.md) | 开发集中 720 道无上文题，三方对照需要本机冻结的参考结果 |
| 按一次空格是否完整提交 | [引擎回放](../MobileBench/HEADLESS.md) | 检查最终提交和剩余拼音，不能代替宿主输入框测试 |
| 真实打字速度、中途输错与长时间满库输入是否流畅不卡 | [流式闭环流畅度评测（FlowBench）](FLOW_BENCHMARK.md) | 按真人非均匀击键节律、四档实证按错率（含盲打自愈与中途退格）及连续长文满库淘汰，度量单键尾延迟、空格前闪跳、KSPC 与长程零衰减 |
| 手机上是否好打 | [千题操作指南](../MobileBench/suite/README.md) · [题库审查](../MobileBench/suite/AUDIT.md) · [早期 80 题](../MobileBench/README.md) | 分开看候选、抄写和设备观察。离线引擎得分不能代表触控体验 |
| 和搜狗、百度相比如何 | [Mac 1.0 的八类对照](../README.md#历史版本与搜狗百度的对照) | 20,352 道历史离线题，按首选文字计分。仓库不含原始题目或竞品引擎 |

想复现实验，请从[训练目录](../Training/README.md)选择可用数据。模型交叉熵、首选命中率和上屏成功率衡量的是不同环节。
