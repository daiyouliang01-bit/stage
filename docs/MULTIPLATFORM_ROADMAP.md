# MacStage 多平台客户端架构路线图（macOS + Windows）

## 1. 核心架构决策：双端独立原生客户端 + 共享 Rust 核心

经实测统计当前 `macos-app/Sources/` 约 **21,140 行** Swift 代码：
- **纯业务与排版逻辑**：约 **2,576 行（~12%）**，包括 `StageLayout`（严格等宽零重叠分列与视口计算）、`RibbonStrip`（自由拖拽重排与锁区算法）、`EntityMerger`、`FocusRailOrder`、`AgentActivityFeed`、`AppQuota` 解析合并、`FileTailReader`、`Models`。
- **操作系统深度绑定层**：约 **18,560 行（~88%）**，包括窗口移动/置顶、跨进程截图流、非激活浮动面板、输入法与剪贴板交互、原生控件。

因此采用 **「双端独立原生客户端 + Rust 纯逻辑内核」** 方案：
- **macOS 客户端（当前主线）**：继续使用 SwiftUI + AppKit，保留无与伦比的毛玻璃质感、非激活 `NSPanel` 焦点控制与 `AXUIElement` 原生体验；
- **共享核心 `core/`（Rust Crate）**：将 ~12% 跨平台核心算法用 Rust 重构并通过 **UniFFI** 同时暴露给 Swift（macOS）和 Rust/WinRT（Windows）；
- **Windows 客户端（规划中）**：基于 Rust 官方 `windows-rs` 构建高性能窗口调度引擎，配合 WinUI 3 / 轻量原生面板实现一致的「空间卡片墙 + 1/2/3 栏统一舞台 + 40pt 自由拖排底栏」体验。

---

## 2. 规划仓库目录结构

```text
MacStage/
├── core/                  # [规划] Rust 共享核心（layout / ribbon / quota / feed / tail）
│   └── uniffi/            # 自动生成 Swift / C# / C++ 绑定
├── macos-app/             # [已上线] SwiftUI + AppKit 原生 macOS 客户端
├── windows-app/           # [规划] Rust (windows-rs) + WinUI 3 / Tauri Windows 客户端
├── config/                # 跨平台 Agent 匹配规则（agents.json 等）
├── scripts/               # 构建、测试、离线背景/演示渲染工具
└── docs/                  # 架构决策 ADR、词汇表、跨端设计
```

---

## 3. macOS 与 Windows 核心能力映射

| 模块 | macOS 实现（SwiftUI + AppKit） | Windows 对应实现（Rust `windows-rs`） |
| :--- | :--- | :--- |
| 窗口枚举与进程发现 | `CGWindowListCopyWindowInfo` + `NSWorkspace` | `EnumWindows` + `QueryFullProcessImageNameW` + `DwmGetWindowAttribute(DWMWA_CLOAKED)` |
| 1/2/3 栏真窗几何调度 | `AXUIElementSetAttributeValue` (`AXPosition` / `AXSize`) | `BeginDeferWindowPos` / `DeferWindowPos` / `EndDeferWindowPos`（原子批量排版） |
| 窗口最小尺寸保护 | 自动探测 `NSWindow.minSize` 钳位并持久化 | 拦截 `WM_GETMINMAXINFO` / 读回 `GetWindowRect` 最小宽高学习 |
| 舞台层叠与防遮挡 | `StageBackdropWindow` + `order(.below, relativeTo:)` | `SetWindowPos` / `Z-order` 精确控制 + `SetWinEventHook(EVENT_SYSTEM_FOREGROUND)` |
| 非激活浮动面板 | `NSPanel(.nonactivatingPanel)` + SwiftUI 手势 | `WS_EX_NOACTIVATE \| WS_EX_TOOLWINDOW \| WS_EX_TOPMOST` |
| 空间模式实时画面 | `ScreenCaptureKit` (`desktopIndependentWindow:`) | **`DwmRegisterThumbnail`**（硬件零权限实时缩略图）或 `Windows.Graphics.Capture` |
| 控件摘要 / 输入投递 | `AXUIElement` 树遍历 + `CGEvent` | Windows UI Automation (`IUIAutomation`) + `SendInput` / `WM_PASTE` |
| 背景流光渲染 | `AVPlayer`（`bg-dusk.mp4` / `bg-dawn.mp4`） | DirectComposition / MediaFoundation（直接复用同源 `.mp4` 资产） |

---

## 4. 分阶段推进里程碑

1. **Phase 1（当前）**：完善 macOS 单端 GitHub 开源/源码可用发布（脱敏、双协议、CI、通用 App 兼容验证）。
2. **Phase 2（Rust Core 抽离）**：在 `core/` 建立 `macstage-core` crate，将 `StageLayout`、`RibbonStrip`、`EntityMerger`、`AppQuota` 等 300+ 单测等价迁移至 Rust `cargo test`，并通过 UniFFI 接入 `macos-app`。
3. **Phase 3（Windows 引擎原型）**：基于 `windows-rs` 实现多窗 `DeferWindowPos` 批量 1/2/3 栏等宽平铺、`DwmRegisterThumbnail` 空间卡片墙与原窗口位置借还日记。
4. **Phase 4（Windows 完整客户端）**：补齐 Windows 40pt 自由拖排底栏、系统托盘、`Dusk / Dawn` 双主题与 MSIX / Winget 分发。
