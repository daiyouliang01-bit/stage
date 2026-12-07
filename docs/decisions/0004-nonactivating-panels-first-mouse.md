# ADR-0004 非激活浮动面板与首次点击

## 背景
环绕舞台的顶栏、左栏、右抽屉是 `.nonactivatingPanel` 样式的 `NSPanel`：用户点击它们时，不应该把 MacStage 激活到前台、抢走中间真实 App 的焦点。
但默认的 `NSHostingView` 的 `acceptsFirstMouse` 为 `false`，当 MacStage 不是前台 App 时，第一次点击会被吞掉，表现为“点 App 图标没反应”。
此外，`NSHostingView` 默认的 `sizingOptions` 会根据 SwiftUI 内容反向修改面板尺寸，导致切换模式时面板跳动。

## 决策
- 所有环绕舞台面板都使用 `FirstMouseHostingView`：`acceptsFirstMouse` 返回 `true`，`mouseDownCanMoveWindow` 返回 `false`，并将 `sizingOptions` 设为 `[]`。
- 面板和背景窗均设置 `animationBehavior = .none`，避免切回空间模式时出现淡出残影。
- 尺寸只由 `PerimeterStageController.syncStageLayout` 根据 12pt 外边距 / 10pt 内间距计算后 `setFrame`。
