# Stage 接手指南

macOS 从 `macos-app/Sources/MacStageApp.swift` 启动。Swift 客户端独立实现窗口逻辑。Windows 从 `windows-app/src/main.rs` 进入并依赖 `core/`。同一条规则在两端要分别验证。

## 从一个用户动作开始

1. 空间点开窗口时先看 `MissionStore+Spatial.openSpatialPeek`。双击进舞台沿 `StageViews → MissionStore+Stage.enterStageAndFocus → RibbonSelection → PerimeterStageController → WindowTilingEngine → AXWindowGateway` 追。模式见 [术语表](docs/GLOSSARY.md)，多屏坐标见 [ADR 0005](docs/decisions/0005-multi-display-coordinates.md)。
2. 用两个同名窗口做例子。A 关闭之后 B 要保有自己的身份、草稿和原位。进程分组在 `EntityMerger.WindowOwners`，最新观测在 `MissionStore.latestWindow`。UI 展示可以缓存，操作必须重新核对物理窗口和当前请求。
3. 日志协议见 [ADR 0006](docs/decisions/0006-borrow-and-return-windows.md)。Windows 从 `StageApp.handle_action` 跟到 `StageTiler`、`StageJournal`、`core/src/journal.rs`。同时检查普通归还、紧急恢复与 CLI。
4. 桌面消息沿 `MissionStore+Conversation → DeliveryCoordinator → DirectInputInjector`。命令行任务走 `AgentRunner`。键盘事件发出不能推断对方收到消息。配额展示、通知与剪贴板分别看 `MissionStore+Widgets`、`MissionStore+AgentFeed` 和 `ClipboardShelfService`。
5. SQLite 错误先结束语句借用，再处理故障。只在临时库做损坏测试。

## 验证

先看 [本地命令及副作用](docs/agents/commands.md) 和 `.github/workflows/`。每个回归保留旧行为的最小反例、种子、生成器、收缩器及修复后的断言。分开记录行为属性、源码守卫、数学模型和桌面实测。

常规构建用 `swift build`。`scripts/build.sh` 会安装或替换并重启 App，`scripts/verify_stage.py` 会操作真实桌面。避免将签名配置、个人数据库和恢复文件写入补丁。
