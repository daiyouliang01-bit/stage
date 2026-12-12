# 术语表

代码里部分名字来自开发过程中的比喻或历史方案。读代码前先对照这张表。

## 模式与舞台

| 代码中的词 | 含义 |
| :--- | :--- |
| `ViewMode.spatial` / 空间 | 主窗口内的卡片墙 |
| `ViewMode.stage` / 舞台 | `ribbonMaxColumns` 表示偏好栏数。单栏称为聚焦，多栏称为连排 |
| `focus` / `ribbon` | 旧持久化值，由 `ViewMode.fromPersisted` 读成舞台。旧 focus 还会设置单栏偏好 |
| perimeter / 环绕舞台 | 聚焦 + 连排共用的运行时：主窗口隐藏，背景窗 + 四周浮动面板围住真实窗口。入口 `PerimeterStageController`，几何计算 `StageLayout` |
| backdrop / 背景窗 | `StageBackdropWindow`，全屏，压住非目标窗口 |
| slot / 槽位 | 真实窗口被放置的矩形区域（`StageLayout.stageSlot`、`ribbonColumns`） |
| well | 背景窗上画出的槽位底板（`activeWellRectsInBackdrop`） |
| `Stage*` 前缀 | 历史上泛指整个应用，**没有统一含义**（`StageEntity` 数据模型、`StagePalette` 主题色、`StageLayout` 布局…） |

## 实体与窗口

| 代码中的词 | 含义 |
| :--- | :--- |
| `StageEntity` | 舞台上的一项：一个 App 或 Agent（多窗口时每个窗口一项），由 `EntityMerger` 生成 |
| `entity.id` / `baseId` | `id` 对应单个窗口（多窗口时形如 `agent-claude#win-27906`），`baseId` 标识同一进程的分组，可能包含 PID。规则见 `EntityMerger.WindowOwners`。操作前仍要核实原生窗口身份 |
| `WindowTilingEngine` | 用 AX 移动、缩放、置顶真实窗口，并记录恢复日志（原名 `StageViewportDocker`） |
| `tiledEntityId` | 当前被平铺到舞台上的实体（原名 `dockedEntityId`） |
| `RibbonStrip` | 全量可滚动连排视口与左侧冻结固定列纯逻辑（见 `RibbonSelection.swift`） |
| `openSpatialPeek` | 空间卡片单击放大：借用真窗到屏幕中央，点回 MacStage 归还（`MissionStore+Spatial.swift`） |
| dock | 仅指顶栏小组件栏：`PebbleDockView` |
| `AXWindowGateway` | 全项目唯一的 AX 窗口读写封装 |
| journal | 平铺前记下的原始窗口位置/尺寸，退出时恢复（`/tmp/macstage-viewport-journal.json`） |
| curtain / park / tombstone | 已移除（空间放大已迁至 `MissionStore+Spatial` 真窗借还，不再停放幕后或后台强行拉起关闭的窗口） |

## 卡片内容

每个应用用哪种来源，由 `AppProfile.cardSource` 统一判定。

| 代码中的词 | 含义 |
| :--- | :--- |
| transcript | Agent（Antigravity/Claude/OMP）的会话记录，`SessionTranscriptService` |
| appCard | 访达/终端/系统设置/备忘录/FlClash 的 AX 结构化卡片，`AppCardService` |
| digest | 微信等自绘聊天 App 的截图 + OCR 气泡，`WindowDigestService` |
| surface / live | ScreenCaptureKit 实时画面，`LiveWindowCaptureService` + `WindowStreamPool` |
| `EntityCardContentView` | 空间卡片内容视图，按上述来源渲染 |
| `SpatialCardDisplayStyle` | 全局开关：`.nativeDigest`（上面前三种）或 `.livePreview`（实时画面） |
| `spatialLiveOverrideIds` / `spatialDigestOverrideIds` | 单张卡片对全局开关的覆盖 |
| ROI / crop | 实时画面的裁切区域（归一化 0–1） |

## 其他

| 代码中的词 | 含义 |
| :--- | :--- |
| pebble | 顶栏/底栏的圆角小组件（Agent 额度、FlClash、CPU、下载） |
| shelf / 中转篮 | 剪贴板历史 + 暂存项，可投递到当前 App，`ClipboardShelfService` |
| companion / workbench / 书签耳 | 右侧伴生工作台抽屉（`CompanionDrawerView`），顶栏按钮简写为「书签耳」 |
| `*DTO` | 仅保留给 `agents.json` 文件格式对应的类型（`AgentsConfigFileDTO` 等） |
| Magpie | 本机 AI 网关的只读用量统计（读 `~/.config/magpie`，不调用其端口） |
