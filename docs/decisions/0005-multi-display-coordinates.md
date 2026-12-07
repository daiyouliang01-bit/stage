# ADR-0005 多显示器坐标与舞台屏幕锁定

## 背景
- AppKit 坐标原点在主屏左下角、y 轴向上；AX / Quartz（`kAXPositionAttribute`、`CGWindowListCopyWindowInfo`）原点在主屏左上角、y 轴向下。
- 两者互转时一律绕 `NSScreen.screens.first!.frame.height`（主屏高度）翻转：`quartzY = mainScreenH - appKitMaxY`。在双屏布局（`0..1440` + `1440..3360`）下已验证。
- 进入环绕舞台后主窗口被 `orderOut`，此时 `mainWindow.screen` 为 `nil`，回退到 `NSScreen.main` 可能跳到另一块屏幕，表现为切换时舞台在两块屏幕之间跳动。

## 决策
- 进入聚焦 / 连排时把当前屏幕记入 `pinnedStageScreen`，整个会话期间都用它；回到空间模式时清空。
- AX 设置位置会把外部窗口搬到锁定的屏幕上，不管它原来在哪块屏幕。
- 窗口受最小尺寸限制放不满槽位时，在槽位内居中（见 `performAXTilingBatch`）；窄屏 3 栏当系统硬性最小宽度之和超出槽位时，保留全部列数并把超出量对称均分到相邻缝隙（见 `StageLayout.ribbonColumnsAllowingOverlap`）。
