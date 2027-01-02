# 字在 iPhone 和 iPad 键盘

[文档目录](../docs/README.md) · [启用键盘](#启用键盘) · [设置和学习数据](#设置和学习数据) · [开发者构建](#构建与真机安装)

## 启用键盘

适用于已安装字在 App 的设备。工程最低系统版本为 iOS / iPadOS 16.4。

1. 打开「字在」，选择 26 键或九宫格，确认学习开关和主题。
2. 打开「设置 → 通用 → 键盘 → 键盘 → 添加新键盘…」，在第三方键盘中选择字在。无需开启「允许完全访问」。
3. 回到字在 App 的试用框，长按地球键，选择「字在输入法」。在 26 键中文模式输入 `nihao`，点候选「你好」确认上屏。

| 浅色外观（简拼整句与候选栏） | 深色外观 |
|---|---|
| ![字在 iOS 浅色键盘](../docs/ios-light.png) | ![字在 iOS 深色键盘](../docs/ios-dark.png) |

## 输入与选词

| 操作 | 效果 |
|---|---|
| 输入拼音后点「分词」 | 插入音节分隔符。想保留原字母时点「确认」 |
| 横滑候选栏或点右侧展开按钮 | 查看更多候选。长按候选可置顶 |
| 按住空格并左右滑动 | 移动光标 |
| 长按退格 | 连续删除。空闲时双击空格可以输入句号 |

## 设置和学习数据

首次使用请先打开字在 App。宿主将偏好与清空请求原子写入共享组。键盘在出现时和收到变更通知时读取，未取得有效设置时暂停学习。键盘中单独切换的主题、布局会保留到下次在宿主中重选该项。九宫格左右停靠只保存在键盘中。

词频和置顶偏好只存在键盘私有数据库。清空由键盘在收到通知或下次启用时执行。失败后暂停学习并在下次读取时重试。宿主无法从只读键盘取得完成回执。详见 [Apple 自定义键盘访问说明](https://developer.apple.com/documentation/uikit/configuring-open-access-for-a-custom-keyboard)。

## 构建与真机安装

需要完整 Xcode、iOS SDK 和 Python 3。在仓库根目录执行。脚本会重新生成工程，请在 [gen_xcodeproj.py](gen_xcodeproj.py) 中维护工程配置。

```sh
./iOS/build.sh
./iOS/Tests/run.sh
```

[构建脚本](build.sh)准备离线资源、检查已有图标，再构建 arm64 模拟器版和未签名的真机版。[测试脚本](Tests/run.sh)在模拟器执行回归。编译通过仍需签名和真机输入验证。

1. 用 `open iOS/QingPinIOS.xcodeproj` 打开工程。
2. 在 **Signing & Capabilities** 中为两个目标选择同一开发团队。公开工程使用 [Store.xcconfig](../Store.xcconfig) 的默认标识。正式构建前在仓库根目录创建已忽略的 `Store.local.xcconfig`，写一行 `ZIZAI_BUNDLE_ID = 你的正式宿主标识`。键盘扩展在其后追加 `.keyboard`，两个目标共享 `group.宿主标识`。请在签名配置中启用同一群组。
3. 连接 iPhone 或 iPad，在 Xcode 中选择该设备，按 `⌘R` 安装并运行。
4. 按[启用步骤](#启用键盘)切换到扩展，实测连续输入、分段选词、删除、布局切换和学习设置。分别记录 iPhone 和 iPad 结果。

## 工程入口

- 宿主 `QingPin.app` 负责引导和偏好设置。键盘扩展 `QingPinKeyboard.appex` 通过 [QPSharedConfig](Shared/QPSharedConfig.m) 读取配置。[扩展清单](Keyboard/Info.plist)关闭了 `RequestsOpenAccess`。
- [键盘控制器](Keyboard/KeyboardViewController.m)负责预编辑、上屏和内存告警处理。[触控网格](Keyboard/QPKeyGridView.m)和[候选栏](Keyboard/QPCandidateBarView.m)处理交互。
- 与 Mac 共用 [Sources](../Sources/) 中的引擎和一份 [Zizai-1（ModernLMv2-8M）模型](../Training/MODEL.md)。验证共享代码改动时需分别运行两端测试。
