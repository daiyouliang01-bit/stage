# 设计决策记录（ADR）

记录开发中用真机验证过的 macOS 行为与由此做出的选择。改动相关代码前先读对应条目。

| 编号 | 主题 | 涉及代码 |
| :--- | :--- | :--- |
| [0001](0001-in-place-codesign.md) | 原地重签，绝不重建 .app | `scripts/build.sh` |
| [0002](0002-no-display-capture.md) | 禁止整屏截图，避免 TCC 弹窗 | `DebugHarness.swift`、`PerimeterStageController.snapshotPerimeterStageComposite` |
| [0003](0003-raising-external-windows.md) | 外部窗口置顶与背景窗锚定 | `WindowTilingEngine.bringAppToFrontSync`、`PerimeterStageController.anchorBackdropBelowTiledWindows` |
| [0004](0004-nonactivating-panels-first-mouse.md) | 非激活浮动面板与首次点击 | `FirstMouseHostingView`、`StageFloatingPanel` |
| [0005](0005-multi-display-coordinates.md) | 多显示器坐标与舞台屏幕锁定 | `pinnedStageScreen`、`performAXTilingBatch` |
| [0006](0006-borrow-and-return-windows.md) | 窗口借用与归还 | `WindowTilingEngine`、`MissionStore+Peek` |
