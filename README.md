<div align="center">

<img src="docs/images/stage.png" width="76" alt="" />

# Stage（MacStage）

**纯原生 macOS & Windows 桌面与 AI Agent 统一工作台**

*把编辑器、终端、浏览器和 AI 对话放上同一个舞台。固定正在写的代码，随手切换旁边的窗口。*

**简体中文** · [繁體中文](README.zh-Hant.md) · [English](README.en.md) · [日本語](README.ja.md)

[![macOS](https://img.shields.io/badge/macOS-14%2B%20SwiftUI%20%2B%20AppKit-000000?logo=apple&logoColor=white)](macos-app)
[![Windows](https://img.shields.io/badge/Windows-10%2F11%20Rust%20%2B%20Win32%2FDWM-0078D6?logo=windows&logoColor=white)](windows-app)
[![Rust core](https://img.shields.io/badge/Core-Rust%20%2B%20C11%20ABI-DEA584?logo=rust&logoColor=black)](core)
[![macOS CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/ci.yml/badge.svg)](https://github.com/daiyouliang01-bit/stage/actions/workflows/ci.yml)
[![Windows CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml/badge.svg)](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml)
[![Formal Proofs](https://img.shields.io/badge/Z3%20%2F%20BMC-models-16a34a)](docs/INVARIANTS_AND_PROOFS.md)
[![Property Tests](https://img.shields.io/badge/Property%20Tests-Swift%20%2B%20Rust-2563eb)](docs/BUG_TO_PROPERTY_LEDGER.md)
[![License](https://img.shields.io/badge/License-PolyForm--NC--1.0%20%7C%20Commercial-d97706)](LICENSE)

<br />

<img src="docs/images/hero-stage-workflow.gif" alt="MacStage 实机工作流演示" width="92%" />

<sub>▲ <b>macOS 实机演示</b>　Dawn 晨光 · 单栏与中转篮 → 双栏对照 → 三栏并排 → Dusk 暗夜 · 空间卡片墙</sub>

[为什么做 Stage](#why) · [真实界面与动图演示](#gallery) · [舞台操作](#controls) · [自适应引擎](#engine) · [实测与验证](#tests)<br />
[安装与构建](#install) · [跨平台架构](#architecture) · [隐私与权限](#privacy) · [参与贡献](#contributing) · [授权协议](#license)

</div>

---

<a name="why"></a>

## 为什么做 Stage？

一边等 Codex 修改代码，一边查 API 文档。终端报错，想把日志拉到编辑器旁边。刚排好窗口，另一个 Agent 又完成了任务。

这几次切换里，真正需要换掉的往往只有右半屏。Stage 把桌面分成 **1 / 2 / 3 栏**，用底栏选择每一栏里的真实应用窗口。你可以让编辑器一直留在左边，也可以退到空间模式，看看其他任务进行到了哪一步。

| 工作场景 | 反复出现的问题 | Stage 的做法 |
| :--- | :--- | :--- |
| **编程与调试** | 切到终端后，报错对应的源码被盖住 | 双击固定编辑器，在另一栏切换终端、文档和 AI 对话 |
| **多 Agent 并行** | 来回打开各个工具，确认最新回复和剩余额度 | 从顶栏查看可识别的活动和本机额度，再进入对应窗口检查结果 |
| **双屏工作** | 同一个浏览器里，文档要留在主屏，监控要单独放到副屏 | 拖出监控窗口的图标，文档仍在原来的栏位 |
| **查资料与写作** | 参考页、笔记、图片和复制过的链接散落各处 | 双栏对照，切回单栏时用右侧中转篮暂存素材 |

---

<a name="gallery"></a>

## 真实界面与动图演示

> 这一节展示 macOS 客户端的实机画面。后面的「京都散步」是操作动画，Windows 的安装与快捷键单独列在下方。

### 1. 统一舞台 · 单栏聚焦与中转篮 / 双栏对照 / 三栏并排

<table>
  <tr>
    <td width="50%" align="center" valign="top">
      <img src="docs/images/01-stage-1col-focus.jpg" alt="单栏聚焦 + 右侧中转篮" /><br />
      <strong>单栏聚焦 + 右侧中转篮</strong><br />
      <sub>主窗口留给创作，右侧暂存复制的文字、图片和文件。</sub>
    </td>
    <td width="50%" align="center" valign="top">
      <img src="docs/images/02-stage-multi-col.jpg" alt="三栏并排 + 固定尺寸窗口居中" /><br />
      <strong>三栏并排 + 固定尺寸窗口居中</strong><br />
      <sub>文本编辑、脚本编辑器和计算器并排。计算器按自身尺寸居中。</sub>
    </td>
  </tr>
</table>

- **原生窗口** · 在左栏用输入法写代码，右栏直接操作浏览器，应用自己的菜单和快捷键仍然可用。
- **布局细节** · macOS 的上下栏各高 `44pt`，栏间预留 `6pt`，右侧抽屉与主栏相隔 `4pt`。可用宽度不够时，Stage 会根据窗口的最小尺寸调整栏数。

### 2. 新开 App 自动接管 · 从启动窗口到主窗口

<div align="center">
  <img src="docs/images/demo-auto-adopt.gif" alt="从外部打开计算器，Stage 将它放进单栏并居中，右侧中转篮保持展开。" width="84%" />
  <br />
  <sub>▲ 从外部打开计算器，Stage 将它放进单栏并居中，右侧中转篮保持展开。</sub>
</div>

**从 Dock / Spotlight 打开新应用。** 舞台处于活动状态时，Stage 会识别当前屏幕上符合条件的主窗口。系统浮层、工具面板、原生全屏窗口和临时对话框有各自的处理规则。

**先登录，再进入主界面。** 登录小窗消失后，应用可能新建一个更大的主窗口。Stage 重新核对窗口身份和实际尺寸，避免把登录框的宽高继续套给主界面。

### 3. 统一 `44pt` 顶栏 · AI Agent 动态、额度与 Dawn / Dusk 双主题

<div align="center">
  <img src="docs/images/03-dual-theme-and-topbar.jpg" alt="上方展示顶栏组合与底栏切换器，下方对比 Dawn 晨光和 Dusk 暗夜。" width="92%" />
  <br />
  <sub>▲ 上方展示顶栏组合与底栏切换器，下方对比 Dawn 晨光和 Dusk 暗夜。</sub>
</div>

- **顶栏左侧** · 关注正在运行的应用。活动消息提供线索，点击进入对应窗口查看完整上下文。需要确认任务是否成功时，以原应用的输出为准。
- **订阅额度** · 支持读取 Claude、Antigravity、Codex 等工具可用的本机数据。显示内容取决于各工具提供的字段和更新时间。
- **顶栏右侧** · 从访达、下载、中转篮进入常用操作，或打开显示器菜单、切换主题、呼出 `⌘ K` 命令面板。

<details>
<summary><b>扩展额度显示 · 用 quotas.d 接入自己的工具</b></summary>

在 Mac 顶栏的额度面板打开 `quotas.d`。让本地脚本把状态写到该目录的 JSON 文件，例如 `~/.stage/quotas.d/workbuddy.json`。下面是演示数据，表示 5 小时窗口还剩 82%，输出速度为每秒 58 个 token。

```json
{
  "provider": "workbuddy",
  "name": "WorkBuddy",
  "windows": [{ "label": "5h", "remainingPercent": 82 }],
  "tokensPerSecond": 58
}
```

只写需要显示的状态字段，避免放入账号凭据。完整字段和多账号示例见 [额度接入指南](docs/QUOTA_PROVIDERS.md)。

</details>

### 4. 空间模式 · 从全局卡片墙回到手边的工作

<div align="center">
  <img src="docs/images/04-spatial-wall.jpg" alt="Dusk 暗夜 · 空间卡片墙。单击查看预览，双击回到舞台。" width="92%" />
  <br />
  <sub>▲ Dusk 暗夜 · 空间卡片墙。单击查看预览，双击回到舞台。</sub>
</div>

底栏左侧的 **`⊞  1  2  3`** 在空间模式和三种栏数之间切换。例如你开了几份同名文稿，先在卡片墙里看内容，找到要继续编辑的那一份，再双击回到舞台。

---

<a name="controls"></a>

## macOS 舞台操作 · 把一扇窗口送出去，再接回来

### 京都散步 · 75 秒操作指南

<div align="center">
  <img src="docs/images/tour-zh-Hans.webp" alt="操作动画节选 · 地图与备忘录并排 → 拖出底栏 → 跨屏接回" width="800" />
  <br />
  <sub>▲ 操作动画节选 · 地图与备忘录并排 → 拖出底栏 → 跨屏接回</sub>
</div>

**[查看全部 12 个章节与旁白](docs/promo/tour/zh-Hans.md)** · [字幕文件 (.srt)](docs/promo/tour/Stage-zh-Hans.srt)

### 用地图和备忘录试一次

1. 打开 MacStage，在「系统设置 → 隐私与安全性 → 辅助功能」里允许它调整窗口。需要实景预览时，再开启屏幕录制权限。
2. 打开地图和备忘录。首次使用默认进入舞台，已有用户沿用上次的模式。若看到卡片墙，双击一张卡片回到舞台。
3. 点击底栏 **2**，把两个窗口图标拖到栏内最前面。双击备忘录图标把它固定在首位，再点地图。此时可以边查路线边写行程。
4. 只想写作时点 **1**。需要同时看第三份资料时点 **3**。遇到不能缩小的应用，Stage 可能减少显示的栏数。

**找不到窗口？** 在 MacStage 内按 `⌘ K`，或从其他应用按 `⌃ ⌥ K`，输入应用名或窗口标题并选择。下文的触控板操作和拖出接回适用于 macOS。

### 决定哪些窗口留在舞台

符合条件的普通窗口默认出现在底栏，只有当前可见的栏位参与排版。你可以单独释放一份文稿，同一应用里的其他文稿仍由 Stage 管理。

| 想做什么 | 操作 |
| --- | --- |
| 切换或固定 | 单击图标切换，双击固定到首位，再双击取消。按住图标在栏内拖动可排序。 |
| 临时移出 | 按住底栏图标，向上或向其他方向拖出图标区再松手。图标保留并带箭头。单屏时窗口退到舞台后方，多屏时优先移到松手所在的另一块屏幕。 |
| 继续独立使用 | 在 **macOS 程序坞**中打开已释放的窗口。Stage 不会因这次激活把它排回来。 |
| 重新接管 | 点 **Stage 底栏**上带箭头的图标。多屏时也可按住标题栏，等整扇窗口进入舞台所在屏幕后再松手。窗口太大时直接点图标。 |
| 移动整个舞台 | 拖动顶栏左侧在线人数或滚动消息区，到目标屏幕后松手。也可以用顶栏的显示器菜单。 |
| 暂时收起或关闭 | 黄色按钮最小化，重新选择可恢复。红色按钮关闭文稿，有其他可用窗口时会补位。要暂时独立使用，请拖出图标。 |

手动释放只在当前会话内有效。想结束排版时，在命令面板中选择「归还全部外部窗口」。Stage 会尝试把仍在管理的窗口放回原位。

> [!TIP]
> **同一个 App，两扇窗口。** 把监控面板拖到副屏，API 文档仍留在编辑器旁边。从 macOS Dock 唤起监控只会把它带到眼前。点 Stage 底栏上带箭头的图标，才会把它放回布局。

### 触控板与全局快捷键

- **单栏中转篮** · 按 `⌃ ⌥ S` 展开右侧中转篮。复制地址后，点图钉可以临时保留。历史和固定项只保留到本次会话结束，重要内容请另存。
- **触控板** · 在底栏双指滚动未固定的栏位。在舞台模式下，三指左右滑动切换相邻窗口。如果系统切换了桌面，可改用底栏箭头或下方快捷键。
- **空间模式** · 点击底栏左侧网格查看卡片墙，单击预览，双击进入舞台。使用 AI 工具时，顶栏可显示已识别的活动和本机额度，详见[额度接入](docs/QUOTA_PROVIDERS.md)。

| Mac 快捷键 | 用途 |
| --- | --- |
| `⌃ ⌥ 1` | 空间模式 |
| `⌃ ⌥ 2` / `⌃ ⌥ 3` / `⌃ ⌥ 4` | 单栏 / 双栏 / 三栏 |
| `⌃ ⌥ ←` / `⌃ ⌥ →` / `⌃ ⌥ ↑` | 向左 / 向右滚动底栏，或回到最前 |
| `⌃ ⌥ ,` / `⌃ ⌥ D` | 快捷设置 / 切换外观 |

`⌃` 是 Control，`⌥` 是 Option。若全局快捷键没有响应，检查快捷设置中的开关和系统按键冲突。

---

<a name="engine"></a>

## 陌生 App 自适应引擎 · 识别、排布与归还

把计算器放进三栏布局，它不会变成三分之一屏宽。终端往往只能按字符网格改变大小。有些应用甚至在启动后才决定主窗口尺寸。下面这几条路径决定了 Stage 如何处理这些差异。

| 场景 | 关键实现 | 实际行为 |
| :--- | :--- | :--- |
| **首次打开或登录换窗** | `AdoptionDecision` · `detectTiledWindowReplacement` | 区分主窗口、工具面板和弹窗，登录窗口替换后重新判断 |
| **最小宽度与固定尺寸** | `WindowCapabilities` · `window_capabilities_v3` | 按应用和屏幕缩放保存尺寸信息。布局异常时，可右键底栏图标选择「重置自适应尺寸」 |
| **同名文稿与多进程** | `TilingWavePlanner` · `AXWindowGateway` | 按进程分组，同一进程依次调度。操作前核对窗口身份，避免仅凭标题选错文稿 |
| **外接屏幕断开** | `StageLayout` · 显示器可见区域 | 恢复时把目标外框限制在当前可用屏幕内 |
| **应用拒绝缩放** | `WindowRecoveryJournal` | 写入后回读位置和尺寸。未确认恢复时保留记录供重试 |

> **为什么要记录第一次的位置？** 从双栏切到三栏，再回到单栏，文稿可能已移动三次。Stage 在第一次搬动前保存原位，后续排布沿用这份记录。选择「归还此窗口」时，目标是它最初所在的位置。详见 [ADR 0006](docs/decisions/0006-borrow-and-return-windows.md)。

---

<a name="tests"></a>

## 实测性能与形式化验证

**一次修复，留下一条可复现的反例。** 例如，鼠标按下后底栏刚好重排，松手时光标下已经是另一份文稿。测试要检查被释放的是哪扇窗口，还要验证另一份文稿的位置和接管状态。

| 验证路径 | 入口 | 覆盖范围 |
| :--- | :--- | :--- |
| Swift | `./scripts/test.sh` | 逻辑、系统交互、属性测试和历史断言 |
| macOS 原生双窗 | `./scripts/test.sh --native-windows` | 同名文稿、拒绝缩放、部分归还与重试，需辅助功能权限 |
| Z3 / 有限模型 | [证明清单](docs/INVARIANTS_AND_PROOFS.md) | 核对约束、复现旧规则的反例，在给定边界内检查修复 |
| Rust / Win32 | [Windows CI](.github/workflows/windows.yml) | Rust 核心与模拟测试，以及 Windows 环境中的原生桌面检查 |

> [!NOTE]
> **历史实测 · macOS 27**　旧版记录的热切换为 `21–74 ms`，多栏切换中位数为 `187 ms`。这些数据来自此前的测试环境。本次修改只涉及说明，未重新测量响应时间。

[故障与属性测试台账](docs/BUG_TO_PROPERTY_LEDGER.md) · [验证命令与运行条件](docs/agents/commands.md)

---

<a name="install"></a>

## 快速安装与构建

### macOS · SwiftUI + AppKit

**macOS 14 或更高版本** · 使用 Xcode 16 或更新版本，或配套的命令行工具。下面的命令会构建、签名并启动 `/Applications/MacStage.app`。如果已安装，先保存工作并正常退出。更新时在现有仓库运行 `./scripts/build.sh --release`，保持签名身份一致。

```bash
git clone https://github.com/daiyouliang01-bit/stage.git
cd stage
./scripts/build.sh --bootstrap --release
```

> [!TIP]
> **原地更新与签名。** 已安装的应用请保留原有 `.app` 包。可通过 `MACSTAGE_SIGN_ID` 指定本机签名身份，更换身份可能需要重新授权。详见 [ADR 0001](docs/decisions/0001-in-place-codesign.md)。

### Windows · Rust + Win32 / DWM

**Windows 10 / 11 x64** · 在 [Windows CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml) 成功的运行中下载 `stage-windows-x64`，解压后运行 `Stage.exe`。也可在仓库根目录用 Rust MSVC 工具链构建。

```powershell
cargo build --release --bins --manifest-path windows-app/Cargo.toml
.\windows-app\target\release\Stage.exe
```

Windows 上按 `Ctrl + Alt + 1` 查看卡片，按 `Ctrl + Alt + 2 / 3 / 4` 选择一至三栏，按 `Ctrl + Alt + M` 换屏，按 `Ctrl + Alt + R` 归还窗口。

同一 Windows 会话只运行一个 Stage 窗口控制器。重新打开时会复用已有实例。Stage 运行时，可以用 `Ctrl+Alt+R` 归还窗口；需要从终端恢复时，先退出 Stage，再运行 `Stage-cli.exe --restore-windows`。恢复失败会报告错误并保留原日志。如果日志损坏，或日志里的窗口已经关闭，可以把 `%LOCALAPPDATA%\Stage\journal.json` 移到别处留档，再启动 Stage。

Windows 空间墙按窗口比例排布卡片，支持滚轮和右侧滚动条。单击卡片会立即放大真实窗口，点击周围空白收回。在同一位置双击可直接进入单栏舞台。
把放大的窗口拖到另一块显示器并松手，Stage 会结束预览，窗口保留在放下的位置。
拖动卡片标题可以移动卡片，拖动右下角可以调整大小。手动布局会自动保存。顶栏 Menu 可在自动排布和手动排布之间切换。
当最大化或全屏应用覆盖 Stage 所在屏幕时，Stage 栏会让位给应用。按 `Ctrl+Alt+1` 可回到空间墙。
在 1、2、3 栏舞台中，把鼠标移到底栏滚动，可沿窗口排列前后切换。向下或向右切到后面的窗口，向上或向左切回前面的窗口。
底栏显示应用图标，拖动应用可换序，重启后会保留排列。窗口需要额外宽度时，Windows 会按应用分配栏宽。空间确实不足时，底栏会标出实际栏数，例如 `3→2`。

<details>
<summary><b>开发者选项 · 测试、交叉编译与 Windows 命令行</b></summary>

在 macOS 上构建独立调试版本并运行 Swift 测试。

```bash
swift build
PBT_SEED=238 ./scripts/test.sh --pure-only
```

在仓库根目录运行 Rust 测试。使用 macOS 交叉编译时，需先准备 Rust Windows GNU 目标和 MinGW-w64，再执行最后一行。

```bash
cargo test --release --manifest-path core/Cargo.toml
cargo test --release --manifest-path windows-app/Cargo.toml
./scripts/build-windows.sh --release
```

`Stage-cli.exe --self-test` 运行自检并返回退出码，`--bench` 运行基准测试。`--restore-windows` 会尝试移动窗口，`--reset-capabilities` 会清除已学习的尺寸记录。

</details>

---

<a name="architecture"></a>

## 跨平台架构 · macOS / Rust Core / Windows

Mac 版用 SwiftUI 和 AppKit 绘制界面，通过 Accessibility 操作真实窗口。Windows 版通过 Win32 和 DWM 操作窗口，并直接依赖 `core/`。Mac 版在 Swift 中独立实现布局与归还逻辑，两端需要分别验证。

```mermaid
flowchart TD
  subgraph Mac["macOS · SwiftUI + AppKit"]
    M["MacStageApp / MissionStore"] --> P["PerimeterStageController"]
    P --> T["WindowTilingEngine"]
    T --> X["AXWindowGateway"]
    T --> J["WindowRecoveryJournal"]
  end
  subgraph Win["Windows · Rust + Win32 / DWM"]
    W["StageApp"] --> A["StageTiler"]
    A --> B["Win32 / DWM"]
    A --> R["StageJournal"]
  end
  subgraph Core["core / macstage-core"]
    C["Layout / Capabilities"]
    D["Journal / Window identity"]
  end
  A --> C
  R --> D
```

**从一次点击开始读源码。** 在卡片墙双击一份文稿，沿着下面的路径看它如何进入舞台。想核对它离开时如何归还，接着读恢复日志。

- **macOS**　[StageViews](macos-app/Sources/StageViews.swift) → [MissionStore](macos-app/Sources/MissionStore+Stage.swift) → [PerimeterStageController](macos-app/Sources/PerimeterStageController.swift) → [WindowTilingEngine](macos-app/Sources/WindowTilingEngine.swift) → [WindowRecoveryJournal](macos-app/Sources/WindowRecoveryJournal.swift)
- **Windows**　[StageApp](windows-app/src/app.rs) → [StageTiler](windows-app/src/engine/tiler.rs) → [StageJournal](windows-app/src/engine/journal.rs) · [Rust Core](core/src/lib.rs)

[接手指南](AGENTS.md) · [术语表](docs/GLOSSARY.md) · [设计决策](docs/decisions/README.md) · [跨平台路线图](docs/MULTIPLATFORM_ROADMAP.md)

---

<a name="privacy"></a>

## 隐私、权限与本机数据

- **辅助功能** · Mac 版依靠它读取窗口位置、调整尺寸和归还窗口。打开后仍无法排列时，先检查系统设置里授权的是当前安装的 MacStage。
- **屏幕录制** · 实景预览等功能需要额外权限。只使用基础窗口排布时，可以先跳过。参见 [窗口采集决策](docs/decisions/0002-no-display-capture.md)。
- **窗口恢复** · Mac 上的 `Recovery/viewport-journal.json` 保存窗口的原始位置与身份信息。恢复遇到问题时，先保留日志，避免丢失尚未归还的记录。

macOS 数据目录为 `~/Library/Application Support/MacStage/`，Windows 为 `%LOCALAPPDATA%\Stage\`。中转篮在运行时记录剪贴板历史。投递到其他应用前，请核对目标窗口和内容。反馈问题时请隐去文稿、账号和消息。

---

<a name="contributing"></a>

## 参与贡献 / Contributing

如果某个应用总是挤出栏位，欢迎提交 [GitHub Issue](https://github.com/daiyouliang01-bit/stage/issues)。请附上应用与系统版本、屏幕排列、当前栏数、复现步骤，以及预期和实际的窗口位置。一个能稳定重现问题的最小例子，通常比整屏录像更有帮助。

[参与贡献](CONTRIBUTING.md) · [贡献者协议](CLA.md)

---

<a name="license"></a>

## 源码与授权协议 · 个人非商业免费 / 商用另行授权

个人非商业使用免费，商业用途需另行授权。源码按照 **PolyForm Noncommercial License 1.0.0** 提供。企业内部部署和商业产品集成请参阅商业授权说明。

[非商业许可](LICENSE) · [商业授权](COMMERCIAL-LICENSE.md)
