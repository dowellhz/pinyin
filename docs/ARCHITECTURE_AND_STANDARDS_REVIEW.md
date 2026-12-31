# 字在输入法 1.0.8 工程与网页输入复核

基线为 `v1.0.8`（`82b582d`）。本次在该版本上补充了测试、词库构建选项和文档检查。运行时输入逻辑、发布词库和模型保持不变。工程要求见 [AGENTS.md](../AGENTS.md)。

## 一、复核结论

**原报告高估了测试覆盖范围。** 发布时，安装器和测试脚本都用默认参数生成公开词库。两份文件的 SHA-256 相同，只能算一套词库的结果。此前的自动化测试也不能证明所有浏览器输入框都已恢复。

| 本次复测 | 基础字词 | 索引行数 | 文件大小 | SHA-256 前 12 位 |
|---|---:|---:|---:|---|
| 公开版 `words.bin` | 116,507 | 310,484 | 9.13 MiB | `f1643507ce34` |
| 测试用 `small.bin` | 81,177 | 275,154 | 8.10 MiB | `d4576c7c58d1` |

[词库生成器](../Tools/lexicon.py)默认仍加载所有公开词表。重建的公开词库与 1.0.8 发布构建逐字节相同。[精简测试](../Tests/build_small_lexicon.py)仅在生成主索引时排除 `common.tsv`，不读取本机词典，也不改动独立的短词索引。尝试同时移除 `domains.tsv` 时，“一举两得”失去首选。最终保留整份领域词表和原有断言。

[本地回归](../Tests/run.sh)与 [Mac CI](../.github/workflows/ci.yml)共用同一检查。精简索引必须非空，行数和文件大小都小于公开索引。用公开词库副本替代精简文件的反向测试已按预期失败。

**本机执行 `./Tests/run.sh` 全部通过。** 两份词库都跑了会话、客户端及 WebKit 普通输入框和富文本框测试。安装器、设置和模型排序使用公开词库。720 题离线回归中，首选命中 613 题、前三 651 题、前八 661 题。相对本地冻结的旧版参考，首选新增 79 题、退步 27 题。这组数据衡量候选排序，不能推算浏览器上屏成功率。

## 二、构建与文档检查

- **Mac**　[构建脚本](../build.sh)和测试脚本启用严格警告检查，通过 `python3 Tools/smart.py --check-bundle build/QingPin.app` 校验了随包模型清单。本轮未重跑 iOS 测试或远程 CI。
- **防止断链**　运行 `python3 Tools/check_doc_links.py` 检查 Git 暂存区中的 Markdown 相对文件及目录链接。临时暂存区仅放入变更的 [MODEL.md](../Training/MODEL.md) 与 [README.md](../Training/README.md) 时检出 6 个缺失目标。补齐 `RECIPE_8M.md`、`PROGRESSIVE_8M.md`、`NEXT_8M.md` 及关联的 6 个 CSV / SVG 后通过。共 11 个文件，未包含独立的训练计划草稿。[文档工作流](../.github/workflows/docs.yml)独立执行同一检查，不验证外部网址与段落锚点。
- **历史草稿**　已将 `docs/MAC_APP_STORE_REVIEW.md`、`docs/RELEASE_READINESS.md` 中的个人标识替换为基于 `local.inputmethod.ZiZai` 的示例值，两份文件均已加入 [.gitignore](../.gitignore)。正式构建仍使用独立的本地配置。

## 三、工程结构

[工程索引](ARCHITECTURE_MAP.md)列出了共享引擎、原生推理、Mac 前端、iOS 宿主与键盘的依赖关系。[Candidate](../Sources/Candidate.h)已独立，[Session](../Sources/Session.h)按平台隔离 IMK 状态，[LiveMark](../Sources/LiveMark.h)只处理范围和选区几何关系。

仍有三项维护成本。

1. [Sources](../Sources/) 同层放置 48 个文件，混有共享核心和 Mac 前端。商店宿主和安装器分别位于 [macOS](../macOS/) 与 [Installer](../Installer/)。新增源文件时，应先核对它属于哪些编译目标。
2. 运行时与测试文件各自集中多项职责，修改一个功能时需要同时考虑多条路径。下表按 1.0.8 基线统计。
3. [Mac 构建](../build.sh)、[iOS 工程生成](../iOS/gen_xcodeproj.py)、[单元测试](../Tests/run.sh)和离线评测使用不同的源码清单。主应用编译成功仍可能漏掉独立测试的链接依赖。

| 文件 | 当前行数 | 集中的多块职责 |
|---|---:|---|
| [../Tests/ClientTests.m](../Tests/ClientTests.m) | 4,148 | 虽已拆出 `ClientMocks.inc` 与 `WebInputTests.inc`，主测试文件仍聚合了大量控制器生命周期、翻页与几何断言 |
| [../iOS/Tests/verify_ios.mm](../iOS/Tests/verify_ios.mm) | 4,039 | 隐私事务审计、输入状态机、九宫格、外接键盘、分体布局与截图校验集中在同一入口 |
| [../Sources/Engine.m](../Sources/Engine.m) | 3,606 | 二进制词库读取、全拼/双拼/简拼切分、模糊音展开、拼音纠错与笔画检索合一 |
| [../iOS/Keyboard/KeyboardViewController.m](../iOS/Keyboard/KeyboardViewController.m) | 2,481 | 屏幕尺寸与折痕计算、`UITextDocumentProxy` 读写对账、异步重排、外接实体键盘路由、候选长按菜单合一 |
| [../Sources/Client.m](../Sources/Client.m) | 2,462 | 目标 ID 采样校准（`QPMacTargetTracker`）、回显摘要历史（`QPInlineHistory`）、孤儿/未决标记回收、上下文光标检查与上屏交付合一 |
| [../Sources/SmartRanker.mm](../Sources/SmartRanker.mm) | 2,127 | 异步队列调度、候选树打分融合、二字词无上文重排与九宫格音节先验合一 |
| [../iOS/Keyboard/QPKeyGridView.m](../iOS/Keyboard/QPKeyGridView.m) | 2,013 | 26 键 / 9 键网格排布、分体折痕避让、按键气泡、滑动手势与长按连删合一 |

建议先统一各目标的源文件清单并比较编译输入，再逐步拆分纯几何计算、外接键盘路由和独立数据结构。真实浏览器验收前保持输入状态机和目录布局稳定。

## 四、网页上屏与切框边界

[模拟客户端](../Tests/WebInputTests.inc)可控制标记、选区和回显的时序。[WebKit 测试](../Tests/WebInputTests.m)检查普通输入框与富文本框的最终内容。两类证据适用范围不同。

| 场景 | 测试和行为 |
|---|---|
| 连续输入时回显滞后 | `checkDelayedWebInput` 让宿主在整个按键期间落后，核对空格、数字、回车只提交一次，随后可以继续输入。 |
| 首键标记晚到、起点偏移 | 首键用初始光标和选区定位。已有锚点、空回显且选区随动时，`LeftTwo` 和 `RightTwo` 验证左右偏移 2 个 UTF-16 码元可提交，`LeftThree` 和 `RightThree` 验证偏移 3 个时没有写入。 |
| 退格及分段选词 | `checkEditedWebInput` 验证旧范围恰好与上次写入长度相同、起点不变且选区与回显符合条件时可以继续。长词分段也有覆盖。 |
| 等长改写与冲突回显 | `checkEditedWebGuards` 区分上次实际写入和宿主返回过的其他文字。冲突回显不能作为继续写入的依据。 |
| 临时查询失败 | `checkWebCommitRetry` 验证连续会话里仍有中文候选时，普通选词键被拦截，恢复后需要再按一次。快捷键、切框或明确冲突另行处理，不能保证所有失败都保留候选。 |

[客户端](../Sources/Client.m)在已知滞后时只读一次标记文字。首次等长回显未匹配时还可能复查选区、标记范围和文字，`LateEcho` 明确断言读取两次。不能据此宣称所有路径都只查询一次。

**待实机验收**　旧构建的现场反馈见[输入回归记录](INPUT_RECOVERY.md)。本轮仍需在 1.0.8 的 Chrome 首页、已有对话页和 Edge 划词提问框分别检查连续上屏、退格后立即选词、切框及再次聚焦。若两个输入框共用代理，切换时完全没有可观测信号，未完成的拼音仍可能随焦点带入。持续查询失败也可能使提交暂停。
