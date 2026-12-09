# MacStage

**纯原生 macOS（SwiftUI + AppKit）桌面与 AI Agent 统一工作台**

[![Platform](https://img.shields.io/badge/Platform-macOS%2014%2B-black?logo=apple)](macos-app)
[![Windows](https://img.shields.io/badge/Windows-Rust%20%2F%20Win32-blue)](windows-app)
[![macOS CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/ci.yml/badge.svg)](https://github.com/daiyouliang01-bit/stage/actions/workflows/ci.yml)
[![Windows CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml/badge.svg)](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml)
[![License](https://img.shields.io/badge/License-PolyForm--NC--1.0%20%7C%20Commercial-amber)](LICENSE)

> **English Overview**: **MacStage** is a native macOS desktop and AI Agent workspace built with SwiftUI + AppKit (with a shared Rust `core/` and native Win32/DWM `Stage.exe` client for Windows). Instead of constantly switching windows with `⌘Tab`, it brings all running desktop apps and AI agents together into two seamless views sharing a **right-grouped unified `44pt` flush top bar** (synced across Stage & Spatial, with 4-state Quota/Marquee toggles): a **Spatial Card Wall** for overview and a **Unified Stage** (`1 / 2 / 3` strictly equal-width, zero-overlap real OS windows with crisp `6pt` inter-column gutter, `4pt` drawer gap, and `0pt` flush outer edges) featuring instant External-Launch Auto-Adoption, zero-sandwich Z-order protection, cross-restart SQLite `CapabilityStore` learning, concurrent per-PID tiling waves with 0-IPC settled skip, lossless minimized/fullscreen borrow-return, a `40pt` drag-to-reorder bottom rail, and dual `Dusk / Dawn` themes. Zero external servers, zero open network ports, and 100% local data storage.

[界面与功能图览](#界面与功能图览) · [核心特性](#核心特性) · [演示视频](#演示视频--demo-video) · [性能优化实测](#性能优化实测) · [通用兼容性](#其他电脑--不同-app-能正常使用吗) · [构建与运行](#构建与运行) · [模块架构](#模块架构) · [跨平台架构](#跨平台架构macos--共享-rust-核心--独立-windows-客户端) · [参与贡献](#参与贡献--contributing) · [授权协议](#开源与授权协议个人免费--商用收费)

---

## 演示视频 / Demo Video

https://github.com/user-attachments/assets/db9d2fe9-c13d-4be4-ade9-2b58a75b9604

> 完整演示视频：**`64s · 10 幕 · 1080p @ 30fps`**（含烧录中文字幕、立体声配乐与交互音效，基于 `100%` 脱敏演示数据），依次呈现空间卡片墙、统一舞台 `1 / 2 / 3` 栏严格等宽真窗、顶栏实时额度双跑马灯、**底栏单击冰蓝选中 / 双击暖金 GPU 流光置顶、程序坞接管（方案 A）、看图弹窗上下栏智能避让、三阶段轻量化实测（静默 CPU `0.1%–1.7%`）及 `Dusk / Dawn` 双主题**。成品 `.mp4` 已在 `.gitignore` 中排除以保持仓库轻量，可在本地随时重渲染：
> - 伴随字幕：[macstage-intro.srt](docs/promo/macstage-intro.srt)
> - 分镜与旁白脚本：[voiceover-script.md](docs/promo/voiceover-script.md)
> - 离线重渲染脚本：[render_promo.swift](scripts/render_promo.swift) / [generate_promo_audio.py](scripts/generate_promo_audio.py)

---

## 界面与功能图览

> 以下图片均基于 **100% 脱敏演示数据** 与离线渲染生成，完整展示 MacStage 在空间调度、真窗并排、顶栏实时监控、底栏交互及性能优化上的核心设计。

### 1. 空间模式 · 全局卡片墙

![空间模式全局卡片墙](docs/images/01-spatial-wall.jpg)

- **自适应瀑布流总览**：将所有运行中的桌面应用与 AI Agent 收拢在同一空间卡片墙中，支持「原生会话流 / 实景画面」切换与自动瀑布流排布。
- **零延迟焦点交互**：顶部居中匀速跑马灯（`28 pt/s`）汇总多 Agent 实时动态，点击可直达对应卡片；**单击卡片放大查看细节，双击直接切入统一舞台聚焦该窗口**。

### 2. 统一舞台 · 1 栏聚焦与多栏严格等宽真窗

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/images/02-stage-1col-shelf.jpg" alt="1 栏聚焦与右侧中转篮" />
      <br />
      <strong>1 栏聚焦 + 右侧中转篮</strong>
    </td>
    <td width="50%" align="center">
      <img src="docs/images/03-stage-multi-col.jpg" alt="2/3 栏严格等宽零重叠并排" />
      <br />
      <strong>2 / 3 栏严格等宽零重叠真窗</strong>
    </td>
  </tr>
</table>

- **调度真实系统窗口 & 极速平滑切窗**：切入舞台后隐藏主窗，以全屏背景窗与四周非激活浮动面板（ADR-0004）托底，中间直接调用 macOS Accessibility API 平铺**真实 App 窗口**（点击不抢焦点，原汁原味保留每个 App 的快捷键、滚动与右键）。采用 **`6pt` 栏间呼吸缝隙 / `4pt` 右侧中转篮间距 / `0pt` 外缘贴边** 几何规范，结合**并发按 PID 平铺波次**与 **0-IPC 稳态跳过**，macOS 27 真机实测切窗延迟低至 **`min=27ms, p50=187ms`**。
- **1 栏中转篮 + 2/3 栏严格等宽自动降栏 + 跨重启学习**：1 栏聚焦时右侧常驻「中转篮 & 剪贴板」，支持一键采集访达文件或跨 App 投递；切至 2/3 栏时由**跨重启 SQLite `CapabilityStore`** 自动学习并持久化各 App 最小宽度与能力画像（例如「系统设置」固定 `740pt`），在 `1440pt` 屏幕下遇超宽窗口自动降为严格等宽 `2→1` 或 `3→2`，绝不遮挡或大小眼。
- **新开应用即时自动接管、零夹心 Z 序 & 最小化/全屏无损借还**：内置 **External-Launch Auto-Adoption 状态机**，从 Dock / Spotlight / 终端新启动的应用瞬间自动纳入舞台并精准落槽；**零夹心层（zero-sandwich）Z 序引擎**实时防止非活跃窗夹入平铺窗之间，并支持**最小化/全屏窗口无损借还**（真机验证 **`0` 泄漏**）。

### 3. 顶栏实时本地额度双跑马灯 & Dusk / Dawn 双主题

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/images/04-quota-marquee.jpg" alt="顶栏本地实时额度双跑马灯" />
      <br />
      <strong>顶栏本地直读额度 + 实时输出速度跑马灯</strong>
    </td>
    <td width="50%" align="center">
      <img src="docs/images/05-dual-theme.jpg" alt="Dusk 暗夜与 Dawn 晨光双主题" />
      <br />
      <strong>Dusk 暗夜 / Dawn 晨光双主题（可选仅上下栏动态背景）</strong>
    </td>
  </tr>
</table>

- **右对齐分组统一 `44pt` 零外缘顶栏（空间 & 舞台完全同步）+ 4 态额度/跑马灯切换**：空间模式与统一舞台共享同一套**右分组 `44pt` 贴边零外缘顶栏**（控件布局与状态实时同步，取消冗余顶栏分栏切换、时钟与自绘 Dock），支持 **4 态切换**（双开 / 仅额度 / 仅动态 / 双收起）；无需任何外部聚合服务，直读本机 Antigravity / Claude / Codex 与多目录模糊兼容 `quotas.d/*.json` 的剩余配额与真实生成速度（`tok/s` 分色显示），自动无碰撞匹配陌生 App，衔接反刷屏公平调度的多 App 通用动态跑马灯，悬停即停查看详情。
- **Dusk / Dawn 双主题与上下栏可选动态背景**：内置星云暗夜（Dusk）与晨光浅色（Dawn）预渲染 HEVC 背景，支持同步跟随系统外观；设置页提供 **「舞台上下栏动态背景」** 可选开关（默认关闭）——开启后**共享同一套播放器**仅在顶栏与底栏呈现柔和流动光影，中间 App 区域保持静态以降低 `WindowServer` 合成功耗。

### 4. `40pt` 统一底栏 · 双击置顶 GPU 流光 & 程序坞接管（方案 A）

![40pt 统一底栏双击置顶流光与程序坞接管方案 A](docs/images/06-bottom-rail-pin-dock.jpg)

| 交互 / 模块 | 效果与设计细节 |
| :--- | :--- |
| **单击选中（冰蓝光标）** | 零延迟聚焦并切出对应 App 窗口；普通选中胶囊采用**冷调冰蓝**渐变描边与聚焦点，对应舞台槽位同步冰蓝边框 |
| **双击置顶（暖金流光）** | 未置顶 App **双击立即排到第 1 位并常驻左侧锁区**（再次双击取消）；采用纯 GPU `CAGradientLayer(.conic)` + `CABasicAnimation` **琥珀暖金流光慢转边框**，不触发 SwiftUI 主线程重排，遮挡或锁屏自动停转 |
| **自由拖排 & 跨线锁定** | 左右拖动任意 App 胶囊自由调序；拖过暖金锁区竖线左侧自动锁定常驻，拖回右侧自动解锁（始终为右侧保留至少 `1` 栏可滚动） |
| **程序坞接管（方案 A）** | 仅只读读取 `~/Library/Preferences/com.apple.dock.plist`，**绝不修改或重启系统 Dock**；左下角 `dock.rectangle` 按钮展开全部系统 Dock 应用网格（带运行绿点与「去开启自动隐藏」快捷跳转），右侧紧邻展示默认 `4` 个**未打开常用 App 纯图标**（开窗后自动让位不重复） |

---

## 性能优化实测

![看图弹窗上下栏智能避让与性能优化实测](docs/images/07-popup-safe-zone-and-perf.jpg)

- **看图 / 子弹窗上下栏智能避让**：针对微信「图片和视频」、预览（Preview）及 QuickLook 等子弹窗，纵向安全区严格收敛在**顶栏下沿 +2pt 至底栏上沿 -2pt**（`StageLayout.clampPopupRect`）；对超限弹窗**先缩尺寸再移位**防被 WindowServer 顶回顶栏之下，图片异步加载撑大后自动二次收敛；遇到拒绝 AX 缩放的看图窗自动临时降级上下栏避让，关窗即恢复。
- **三阶段深度性能优化（Phase 1–3，真机 `top` / `ps` / `sample` 实测）**：

| 指标 | 优化前基线（PID `25053`） | 优化后真·后台闲置态（PID `45747`） | 降幅与关键措施 |
| :--- | :--- | :--- | :--- |
| **后台闲置 CPU** | `top 72.9%` / `ps ~107%` | **静默段 `top 0.1%–1.7%` / `ps 0.0%`** \* | **-98%**：失焦停 `SCStream`、后台动画/跑马灯卸载（`0` 帧空转）、Claude AX 探针仅前台 + 15s 限流 |
| **物理内存（RSS）** | `214 MB` | **`75.7 MB`** | **-64%**：消除第 2 套 HEVC 解码器、OCR 缩略图真降采样与 `autoreleasepool` 及时释放 |
| **上下文切换（CSW）** | `~4,600 / s` | **`~37–165 / s`**（静默段） | **-96%–99%**：会话 `inode + offset` 增量追加读尾（免全量重复解析）、OCR 帧像素与语义双判重 |
| **切窗响应 & 零泄漏实测** | — | **macOS 27 真机 `min=27ms, p50=187ms`，`0` 泄漏** | 并发按 PID 平铺波次 + **0-IPC 稳态跳过** + 跨重启 SQLite `CapabilityStore` + 零夹心 Z 序 + 最小化/全屏无损借还 |
| **工程质量门禁** | — | **`407` 单元测试 + `111` Swift 缩减属性测试（覆盖 `BUG-001..100`）+ `80/80` Z3/BMC 形式化证明 & `44/44` 源码一致性核验** | `swift build` **0 源码警告**、`core/`（`46/46`）与 `windows-app/`（`26/26` + `18/18 --self-test`）全绿 |

> \* 注：切至其他应用进入后台闲置时，静默期 `top %CPU` 为 `0.1%–1.7%`，每隔 ~8–10 秒有一次短暂周期巡检脉冲（`28.9%–35.3%`）后立即回落至 `0.1%`。

---

## 核心特性

- **统一双视图：`空间` + `统一舞台（1 / 2 / 3 栏）`**
  - **空间模式（`ViewMode.spatial`）**：自适应卡片墙，支持「原生会话流 / 实景画面」切换、自动排布与匀速状态跑马灯；单击放大交互，双击直接进入舞台。
  - **统一舞台（`ViewMode.stage`）**：隐藏主窗并铺开全屏星云/晨光背景窗与四周非激活浮动面板（ADR-0004）；中间槽位直接调度**真实系统窗口**进行 `1 / 2 / 3` 栏**严格等宽零重叠**并排（**`6pt` 栏间缝隙 / `4pt` drawerGap / `0pt` 外缘贴边**），结合**并发按 PID 平铺波次**、**0-IPC 稳态跳过**、**External-Launch Auto-Adoption 即时接管 FSM**、**零夹心 Z 序**与**最小化/全屏无损借还**，窗口较宽时自动降栏绝不相互遮盖。
- **右分组统一单层 `44pt` 零外缘顶栏与通用额度/动态双跑马灯**
  - **空间与舞台同步共享右分组 `44pt` 贴边顶栏**：零外缘缝隙、去冗余控件，支持 **4 态额度/跑马灯切换**与单/双排胶囊视图；
  - 严格直读本机缓存及多目录模糊 Schema `quotas.d/*.json` 的订阅额度与真实输出速度（`tok/s` 分色显示），配合无碰撞陌生 App 自动匹配与反刷屏公平多 App 动态跑马灯，统一 `28 pt/s` 匀速滚动并支持对称柔和淡入淡出与悬停暂停。
- **零配置通用陌生 App 自适应引擎 & 跨重启持久化**
  - 基于 `_AXUIElementGetWindow` 稳定句柄缓存、**跨重启 SQLite `CapabilityStore`**（Lyapunov 零振荡窗口能力学习与缩放分桶缓存）与多窗非劫持归属判定，零白名单自适应 Electron / SwiftUI / Qt / 固定宽 / 紧凑型迷你窗等任意未知 App，并兼容 macOS 27 `pid == -1` 异常恢复。
- **`40pt` 统一底栏与自由拖排**
  - 最左下角提供 macOS **Apps** 启动键与**程序坞接管（方案 A）**入口（点击弹出系统 Dock 应用网格 + 未打开常用 App 纯图标自动让位）；
  - `[1栏 | 2栏 | 3栏]` 快捷切换 + 中段同心胶囊全量 App 轨道（支持**单击冰蓝选中、双击暖金 GPU 流光置顶排第 1 位、自由拖拽排序**与跨锁区固定/解锁）+ 右侧同心细滑块与页码胶囊。
- **双主题与微交互**
  - 内置 **Dusk 暗夜**（星云流光）与 **Dawn 晨光**双主题预渲染无缝循环视频背景（[render_background.swift](scripts/render_background.swift)）；
  - 自带右侧「中转篮 & 剪贴板」与顶部快捷指令投递栏（[DirectInputInjector.swift](macos-app/Sources/DirectInputInjector.swift)）。

---

## 其他电脑 / 不同 App 能正常使用吗？

**可以，核心窗口调度与交互完全通用、零配置开箱即用**：

| 能力层级 | 适用范围 | 说明 |
| :--- | :--- | :--- |
| **通用桌面调度** | **本机任意 macOS App**（含任意未见过的陌生 App：VS Code、Cursor、Safari、Figma、Notion、飞书、钉钉、终端、迷你工具窗等） | 自动枚举所有带窗口的常规桌面进程并分配独立 ID；内置 `_AXUIElementGetWindow` 句柄缓存、Lyapunov 零振荡窗口能力学习与多窗非劫持保护，空间卡片墙、1/2/3 栏真窗等宽平铺、最小宽度学习、40pt 拖排底栏、快捷发送与中转篮全部零配置通用 |
| **AI Agent 识别** | 内置 12 款主流匹配 + 自定义 | 预设支持 Antigravity、Claude、Codex、Cursor、Trae、OpenCode、ChatGPT、OMP 等（见 [config/agents.json](config/agents.json)），可在 UI 内自由增改 |
| **可选专属增强** | 没装则自动静默跳过 | 会话级深度摘要与本地额度读取针对 Antigravity / Claude / Codex / 微信（可选 OCR）提供额外解析；未安装的 App 自动回退通用 AX 卡片或实时画面，不会报错或出现空壳。任意其他 AI 工具或陌生 App 均可通过多目录模糊 Schema `quotas.d/*.json`（见 [docs/QUOTA_PROVIDERS.md](docs/QUOTA_PROVIDERS.md)）实现无碰撞自动匹配并接入顶栏额度与反刷屏通用动态跑马灯 |

---

## 隐私与安全承诺

- **本地存储为主 + 可选代理测速说明**：无自有后端服务器、无后台统计上报、无监听网络端口；所有业务状态仅保存在本机 `~/Library/Application Support/MacStage/`。仅当开启可选的 FlClash 代理延迟检测时，会每隔 `12s` 通过本机代理向 `https://www.gstatic.com/generate_204` 发送一次轻量 `204` 探针（不携带任何用户数据或凭据）。
- **不读取账号密钥与 Token**：订阅额度仅解析公开/本地状态文件中的剩余比例与重置时间，不触碰 OAuth/API Key。
- **安全权限边界**：
  - **辅助功能（必须）**：用于调整真实窗口几何位置、置顶窗口与读写标准控件信息；支持原生借还日志（退出或主动归还时恢复原位置与尺寸，见 [ADR-0006](docs/decisions/0006-borrow-and-return-windows.md)）。
  - **屏幕录制（可选）**：仅开启「实景画面」或自绘聊天软件 OCR 摘要时需要；日常严禁整屏截图（见 [ADR-0002](docs/decisions/0002-no-display-capture.md)）。

---

## 构建与运行

### 环境依赖
- macOS 14.0+（Apple Silicon `arm64`）
- Xcode 16+ 或 Xcode Command Line Tools（Swift 6 / macOS SDK；若仅装 CLT 且默认 SDK 缺失 `SwiftUIMacros`，可用 `MACSTAGE_SDK` 指定如 `MacOSX26.5.sdk`）

### 首次构建与安装
```bash
# 0. 克隆仓库
git clone https://github.com/daiyouliang01-bit/stage.git
cd stage

# 1. 跑纯逻辑与全模块系统测试（407 单元用例 + 111 Swift 缩减属性测试，覆盖 BUG-001..100）
./scripts/test.sh

# 2. 首次在本机创建 /Applications/MacStage.app 并启动（默认 ad-hoc 签名 "-"）
./scripts/build.sh --bootstrap

# 后续仅原地替换二进制并重签重启（不删除 .app，保留已授予的辅助功能/录屏权限）
./scripts/build.sh
```

> [!TIP]
> **保留辅助功能授权技巧（[ADR-0001](docs/decisions/0001-in-place-codesign.md)）**：
> ad-hoc 签名（`-`）在重新编译后可能会让 macOS 重新询问辅助功能授权。建议在「钥匙串访问」创建一个本地自签名代码签名证书，把其 SHA-1 写入被 `.gitignore` 忽略的 `.env.local`：
> ```bash
> echo 'MACSTAGE_SIGN_ID="你的证书SHA1或名称"' > .env.local
> ```
> 之后每次 `./scripts/build.sh` 会自动读取 `.env.local` 原地重签，无需反复重新勾选系统权限。

> [!NOTE]
> **Gatekeeper 提示**：若从未公证的 Release 包安装打开时遇到「无法验证开发者」，请确认源码构建来源后执行：
> `xattr -cr /Applications/MacStage.app`

### Package.swift 增量编译与真机验证
```bash
# 完整 Xcode 环境（根目录即 Package.swift 所在处）
swift build

# 仅 CommandLineTools 且默认 SDK 缺 SwiftUIMacros 时：
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk swift build --build-system native

# 开发构建后运行真机端到端层级与延迟验证
./scripts/build.sh && python3 scripts/verify_stage.py
python3 scripts/measure_latency.py 3
```

---

## 模块架构

```mermaid
flowchart TD
  App["MacStageApp.swift<br/>App 入口 / AppDelegate / 根视图"] --> Store["MissionStore（状态）<br/>+Spatial / +Stage / +Conversation / +Widgets / +Workbench / +AgentFeed / +Appearance / +Peek"]
  Store --> Merger["EntityMerger / FocusRailOrder / RibbonStrip / AgentActivityFeed<br/>实体合并 / 排序 / 舞台视口 / 动态聚合（纯逻辑）"]
  Store --> Sys["SystemService<br/>运行中 App / Agent 发现"]
  Store --> Perim["PerimeterStageController<br/>统一舞台四周非激活浮动面板"]
  Perim --> Layout["StageLayout<br/>网格与槽位几何（纯逻辑）"]
  Perim --> Tiler["WindowTilingEngine<br/>真窗借还 / 最小宽学习 / 置顶恢复"]
  Tiler --> AX["AXWindowGateway<br/>AX 读写封装"]
  Store --> Profile["AppProfile<br/>卡片内容来源判定"]
  Profile --> T["SessionTranscriptService<br/>Agent 会话记录"]
  Profile --> A["AppCardService<br/>AX 结构化卡片"]
  Profile --> D["WindowDigestService<br/>自绘聊天 App OCR"]
  Store --> L["LiveWindowCaptureService + WindowStreamPool<br/>单窗实时画面（可选）"]
  Store --> Tel["TelemetryService + AppQuota<br/>本地实时订阅额度 / Token 速度 / 系统算力"]
  Store --> DB["StorageService + FileTailReader<br/>SQLite 消息/待办/设置 / 容错读尾"]
  Store --> Inj["DirectInputInjector<br/>向外部 App 输入框投递文字"]
```

延伸文档：[`docs/GLOSSARY.md`](docs/GLOSSARY.md) · [`docs/INVARIANTS_AND_PROOFS.md`](docs/INVARIANTS_AND_PROOFS.md) · [`docs/BUG_TO_PROPERTY_LEDGER.md`](docs/BUG_TO_PROPERTY_LEDGER.md) · [`docs/decisions/`](docs/decisions/)

---

## 跨平台架构（macOS + 共享 Rust 核心 + 独立 Windows 客户端）

MacStage 采用 **macOS 与 Windows 各自独立原生客户端 + Rust 共享纯逻辑核心** 架构，不在 macOS 端牺牲原生体验去做强制 UI 统一：
- **[`core/`](core/)**（`macstage-core`）：跨平台共享 Rust 核心与 C-ABI，含 **46 组**等价性与属性测试（零警告）及统一陌生 App 能力学习/模糊额度/反刷屏跑马灯/6pt 栏间几何引擎；
- **[`windows-app/`](windows-app/)**：原生 Rust + Win32 / DWM Windows 10/11 客户端（`Stage.exe`），含 **26 组**引擎/DPI/UIPI/UWP 测试与 **`18/18` 真机 `--self-test`**，支持通过 [`scripts/build-windows.sh`](scripts/build-windows.sh) 本地交叉编译，并由 [Windows CI](.github/workflows/windows.yml) 在真机 `windows-latest` Runner 上执行完整构建、Win32 GUI 冒烟验证并产出便携版 `Stage.exe` / ZIP 与 MSIX 打包产物；
- 详细架构映射与演进路线见 [docs/MULTIPLATFORM_ROADMAP.md](docs/MULTIPLATFORM_ROADMAP.md)。

---

## 参与贡献 / Contributing

欢迎通过 [GitHub Issues](https://github.com/daiyouliang01-bit/stage/issues) 反馈问题或通过 Pull Request 提交改进！提交前请先阅读：

- **[CONTRIBUTING.md](CONTRIBUTING.md)**：本地构建、测试命令、ADR 架构红线与 PR 提交规范；
- **[CLA.md](CLA.md)**：贡献者许可协议（由于本项目采用非商业 + 商业双重许可，合并 PR 前需在模板中勾选同意 CLA）。

---

## 开源与授权协议（个人免费 · 商用收费）

- **个人 / 教育 / 非商业组织**：遵循 **[PolyForm Noncommercial License 1.0.0](LICENSE)**，可免费查看源码、编译、修改与日常使用。
- **企业内部使用或商业产品集成**：需购买商业授权，详见 **[COMMERCIAL-LICENSE.md](COMMERCIAL-LICENSE.md)**。
