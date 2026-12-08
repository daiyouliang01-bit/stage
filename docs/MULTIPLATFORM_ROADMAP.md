# MacStage 多平台客户端架构路线图（macOS + Windows）

## 1. 核心架构决策：双端独立原生客户端 + 共享 Rust 核心

经精简重构后当前 `macos-app/Sources/` 约 **11,617 行** Swift 代码（较重构前 `25,160` 行精简 **53.8%**，零功能损失、0 警告）：
- **纯业务与排版逻辑**：已抽离并双端对齐至共享 Rust 核心 `core/`（`macstage-core`），涵盖 `StageLayout`（严格等宽零重叠分列与视口计算）、`RibbonStrip`（自由拖拽重排与锁区算法）、`EntityMerger`、`FocusRailOrder`、`AgentActivityFeed`、`AppQuota` 解析合并、`FileTailReader`、`WindowJournal`、`Models`。
- **操作系统深度绑定层**：各自保留原生实现，包括窗口移动/置顶、跨进程画面流、非激活浮动面板、输入法与剪贴板交互、原生控件。

因此采用 **「双端独立原生客户端 + Rust 纯逻辑内核」** 方案：
- **macOS 客户端（`macos-app/`）**：继续使用 SwiftUI + AppKit，保留毛玻璃质感、非激活 `NSPanel` 焦点控制、多显示器硬件键持久化与 `AXUIElement` 原生体验；
- **共享核心（`core/`，`macstage-core`）**：Rust 零依赖热点纯逻辑核心并提供 C-ABI（`core/include/macstage_core.h`），通过 23 组等价性与属性测试套件验证；
- **Windows 客户端（`windows-app/`，`stage-win`）**：基于 Rust + Win32 / DWM（`windows-sys`）构建原生 `Stage.exe`（`DeferWindowPos` 批量排版、`DwmRegisterThumbnail` 空间缩略图、借还日志、`PerMonitorV2` DPI 与自检模式），支持 macOS 交叉编译与 Windows CI。

---

## 2. 规划仓库目录结构

```text
MacStage/
├── core/                  # [已实现] Rust 共享核心（layout / ribbon / merger / quota / feed / tail / journal + C-ABI）
├── macos-app/             # [已上线] SwiftUI + AppKit 原生 macOS 客户端（11,617 LOC + 60 PBT）
├── windows-app/           # [已实现] Rust + Win32 / DWM 原生 Windows 客户端（Stage.exe + MSIX 打包）
├── formal/                # [已实现] Z3 / BMC 形式化不变式验证（53/53 证明，0 未解反例）
├── config/                # 跨平台 Agent 匹配规则（agents.json 等）
├── scripts/               # 构建、测试、交叉编译与离线背景/演示渲染工具
└── docs/                  # 架构决策 ADR、形式化证明报告、Bug-to-Property 账本与跨端设计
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

1. **Phase 1（已完成）**：完善 macOS 单端 GitHub 发布（脱敏、双协议、CI、多显示器舞台选择、53.8% 代码精简、60 项属性测试与 53 项 Z3 形式化证明）。
2. **Phase 2（已完成）**：在 `core/` 建立 `macstage-core` crate 与 C-ABI 头文件，将 `StageLayout`、`RibbonStrip`、`EntityMerger`、`FocusRailOrder`、`AppQuota`、`AgentActivityFeed`、`FileTailReader`、`WindowJournal` 迁移并完成 23 组等价性与属性测试套件。
3. **Phase 3（已完成）**：在 `windows-app/` 基于 Rust + Win32 / DWM 实现多窗 `DeferWindowPos` 批量 1/2/3 栏等宽平铺、`DwmRegisterThumbnail` 空间缩略图、原窗口位置借还日志、`PerMonitorV2` 清单、13 组引擎测试、`--self-test`、macOS 交叉编译脚本与 Windows CI。
4. **Phase 4（演进中）**：Windows 真机深度 UI 体验打磨、系统托盘、`Dusk / Dawn` 动态背景接入与签名 MSIX / Winget 正式分发。
