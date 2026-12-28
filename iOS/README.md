# 字在输入法 iOS 版（iPhone / iPad 原生 26 键与九宫格离线拼音输入法）

本目录为字在输入法的 iOS 宿主应用（`QingPin.app`，显示名称「字在」）与系统键盘扩展（`QingPinKeyboard.appex`，显示名称「字在输入法」），与 macOS 版直接共享 [Sources/](../Sources) 核心词库引擎、输入会话状态机（`Session`）与 `8.08 MB` `ModernLM-8M`（`QPCAUS06` INT8）原生语言模型。

| 浅色外观（简拼整句与候选栏） | 深色外观 |
|---|---|
| ![字在 iOS 浅色键盘](../docs/ios-light.png) | ![字在 iOS 深色键盘](../docs/ios-dark.png) |

---

## 一、设计特点

- **仿 iOS 原生视觉与深浅色自适应**
  - 按键配色、1pt 底部阴影、圆角比例、SF Symbols 图标（`shift` / `capslock.fill` / `delete.left` / `globe`）与 iOS 原生简体拼音全键盘保持一致，自动跟随系统与宿主输入框深浅色外观，并根据输入框类型切换蓝色「搜索 / 发送 / 前往 / 完成」回车键。
  - 拼音组词时使用 `setMarkedText:selectedRange:` 在光标处直接展示分音节预编辑串，左下修饰键自动切换为 **「分词」**（`'`），回车键切换为 **「确认」**（上屏原字母）。
- **零死区单画布触控与原生手势**
  - **零死区最近键命中**：整块键盘采用单视图统一命中计算（`QPKeyGridView`），按键缝隙无断触死区；支持双手拇指交叉并发输入（Multi-Touch Rollover）。
  - **原生按键放大气泡**：按下字母/符号键实时绘制单轮廓浮起键帽气泡（`QPCalloutBubbleView`），边缘键自动防裁切。
  - **长按空格滑动移光标**：按住空格键 `0.36 秒` 或横向拖动即进入触控板移光标模式（自动隐藏键帽文字并伴随细腻刻度反馈）。
  - **退格加速与双击空格句号**：按下退格即时响应，长按自动连删加速；空闲时双击空格自动替换为中文句号 `。`（英文模式下为 `. `）。
- **候选栏、多列展开页与低内存保护**
  - 顶栏支持横向流畅滑动选词、长按候选词一键**置顶个人词频**，空闲时提供常用中文标点快捷栏；点击右侧 `⌄` 展开全键盘区域的多列自适应选词面板。
  - 词库与 8M 模型全程只读 `mmap` 映射；收到 iOS `didReceiveMemoryWarning` 时立即释放推理工作缓冲并平滑回退基础词库，严守 iOS 键盘扩展内存上限。
  - **无需开启「允许完全访问」**：`RequestsOpenAccess = NO`，零网络权限，100% 本机离线运行。

---

## 二、编译与安装到真机 / 模拟器

### 1. 命令行一键生成工程并验证编译

在仓库根目录执行：

```sh
./iOS/build.sh
```

脚本会自动编译离线词库、生成 iOS 图标资源与 `iOS/QingPinIOS.xcodeproj`，并同时验证 `iphonesimulator` 与 `iphoneos`（`arm64`）两个目标零警告构建。

### 2. 安装到自己的 iPhone 真机

1. 打开生成的 Xcode 工程：
   ```sh
   open iOS/QingPinIOS.xcodeproj
   ```
2. 在 Xcode 左侧选中 `QingPinIOS` 工程，在 **Signing & Capabilities** 中为 `QingPin` 和 `QingPinKeyboard` 选择你的 Apple ID / Developer Team（若个人免费签名提示 Bundle ID 已被占用，将前缀 `local.inputmethod.QingPin.ios` 改为你自己的反向域名即可，保持键盘扩展以 `.keyboard` 结尾）。
3. 用数据线或无线连接 iPhone，顶部设备选择你的 iPhone，按 **`⌘R`** 运行安装。
4. 在 iPhone 上打开 **「设置 → 通用 → 键盘 → 键盘 → 添加新键盘…」**，选择 **「字在」**，在任意输入框点地球键 🌐 切换到「字在输入法」即可使用。
