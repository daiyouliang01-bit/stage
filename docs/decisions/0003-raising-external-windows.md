# ADR-0003 外部窗口置顶与背景窗锚定

## 背景
聚焦 / 连排模式需要让目标 App 的窗口恰好位于 MacStage 背景窗之上、其余 App 都在背景窗之下。真机验证（macOS 26.5，双显示器）得到的结论：

1. 从 MacStage 的非激活浮动面板里调用 `NSRunningApplication.activate()`，经常**不能**把外部 App 带到前台。
2. `NSWorkspace.shared.openApplication(at:configuration:)` 配合 `activates = true` 能可靠地激活目标 App。
3. 对 Electron App（Antigravity、Claude），即使已经成为 frontmost，其窗口仍会停在刚刚 `orderFrontRegardless()` 的背景窗下方一格（`L0[1]`）。原生 App（微信、终端、系统设置）没有这个问题。
4. MacStage 无法调整别的进程的窗口层级，只能调整自己的背景窗。

## 决策（顺序不可颠倒）
1. 主线程：`backdropWindow.orderFrontRegardless()`，先把所有旧窗口压到背景窗下面。
2. 后台 `axTilerQueue`：对每个槽位先设置 `AXPosition` / `AXSize`，再调用 `bringAppToFrontSync`：`kAXFrontmostAttribute = true` + `kAXMainAttribute` + `kAXRaiseAction` + `openApplication(activates: true)`，然后再设一次 frontmost 和 raise。多个槽位时，当前选中的那个最后处理。
3. 平铺完成后回到主线程（且 `tilingGeneration` 仍是最新一批）：`anchorBackdropBelowTiledWindows` 检查是否有目标窗口还在背景窗下方，有就把背景窗 `order(.below, relativeTo: 最低的目标窗口)`。
4. 不要在后台平铺完成前触发 `onComplete`，否则锚定会基于过时的层级进行。

## 验证
`scripts/verify_stage.py` 的 A 组断言：每次切换后 `L0[0]` 为目标 App、`L0[1]` 为 MacStage 背景窗。
