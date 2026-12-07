# ADR-0002 禁止整屏截图，避免 TCC 弹窗

## 背景
在 macOS 26.5 上，每次重签后首次调用 `/usr/sbin/screencapture` 或 `SCContentFilter(display:)`（整屏采集），都会弹出“想要录制此电脑的屏幕和音频”的系统对话框，打断用户。

## 决策
自检与验证只用不触发弹窗的方式：
- 窗口层级与几何：`CGWindowListCopyWindowInfo`（写入快照的 `onScreenGeometry`）。
- 聚焦 / 连排截图：`snapshotPerimeterStageComposite`，用 `cacheDisplay` 合成 MacStage 自己的面板，外部窗口只画标注框。
- 空间模式截图：`SCContentFilter(desktopIndependentWindow:)` 只抓 MacStage 自己的主窗口。

## 后果
验证截图里看不到外部 App 的实际画面，只能看到它们的位置框。需要看真实画面时，请用户自己截图。
