# MacStage

**纯原生 macOS（SwiftUI + AppKit）桌面与 AI Agent 统一工作台**

[![Platform](https://img.shields.io/badge/Platform-macOS%2014%2B-black?logo=apple)](macos-app)
[![Windows](https://img.shields.io/badge/Windows-Planned%20(Rust)-blue)](docs/MULTIPLATFORM_ROADMAP.md)
[![macOS CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/ci.yml/badge.svg)](https://github.com/daiyouliang01-bit/stage/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/License-PolyForm--NC--1.0%20%7C%20Commercial-amber)](LICENSE)

> **English Overview**: **MacStage** is a native macOS desktop and AI Agent workspace built with SwiftUI + AppKit. Instead of constantly switching windows with `⌘Tab`, it brings all running desktop apps and AI agents together into two seamless views: a **Spatial Card Wall** for overview and a **Unified Stage** (`1 / 2 / 3` strictly equal-width, zero-overlap real OS windows) with a `40pt` drag-to-reorder bottom rail, real-time local quota/token-speed marquee, and dual `Dusk / Dawn` themes. Zero external servers, zero open network ports, and 100% local data storage.

[核心特性](#核心特性) · [演示视频](#演示视频--demo-video) · [通用兼容性](#其他电脑--不同-app-能正常使用吗) · [构建与运行](#构建与运行) · [模块架构](#模块架构) · [跨平台规划](#跨平台规划macos--独立-windows-客户端) · [参与贡献](#参与贡献--contributing) · [授权协议](#开源与授权协议个人免费--商用收费)

---

## 演示视频 / Demo Video

https://github.com/user-attachments/assets/8783181a-c877-4e13-8a4c-e02fd44db4e6

> 完整演示视频：`36s · 1080p @ 30fps`（含中文字幕与旁白，基于 `100%` 脱敏演示数据），展示空间卡片墙、统一舞台 `1 / 2 / 3` 栏实时切换、顶栏实时额度双跑马灯及 `Dusk / Dawn` 双主题效果。成品 `.mp4` 已在 `.gitignore` 中排除以保持仓库轻量，可随时离线重渲染：
> - 伴随字幕：[macstage-intro.srt](docs/promo/macstage-intro.srt)
> - 分镜与旁白脚本：[voiceover-script.md](docs/promo/voiceover-script.md)
> - 离线重渲染脚本：[render_promo.swift](scripts/render_promo.swift) / [generate_promo_audio.py](scripts/generate_promo_audio.py)

---

## 核心特性

- **统一双视图：`空间` + `统一舞台（1 / 2 / 3 栏）`**
  - **空间模式（`ViewMode.spatial`）**：自适应卡片墙，支持「原生会话流 / 实景画面」切换、自动排布与居中匀速状态跑马灯；单击放大交互，双击直接进入舞台。
  - **统一舞台（`ViewMode.stage`）**：隐藏主窗并铺开全屏星云/晨光背景窗与四周非激活浮动面板（ADR-0004）；中间槽位直接调度**真实系统窗口**进行 `1 / 2 / 3` 栏**严格等宽零重叠**并排，自动学习并记忆各 App 最小宽度，窗口较宽时自动降栏绝不相互遮盖。
- **顶栏实时本地额度与匀速双跑马灯**
  - 纯图标切换双排 / 单排额度条；
  - 严格直读本机 App 本地缓存的订阅额度与真实输出速度（`tok/s` 分色显示），右侧衔接分色动态跑马灯，两组跑马灯统一 `28 pt/s` 匀速滚动并支持对称柔和淡入淡出与悬停暂停。
- **`40pt` 统一底栏与自由拖排**
  - 最左下角提供 macOS **Apps** 纯图标快速启动键（右键可在访达打开 `/Applications`）；
  - `[1栏 | 2栏 | 3栏]` 快捷切换 + 中段同心胶囊全量 App 轨道（支持自由拖拽排序与跨锁区固定/解锁）+ 右侧同心细滑块与页码胶囊。
- **双主题与微交互**
  - 内置 **Dusk 暗夜**（星云流光）与 **Dawn 晨光**双主题预渲染无缝循环视频背景（[render_background.swift](scripts/render_background.swift)）；
  - 自带右侧「中转篮 & 剪贴板」与顶部快捷指令投递栏（[DirectInputInjector.swift](macos-app/Sources/DirectInputInjector.swift)）。

---

## 其他电脑 / 不同 App 能正常使用吗？

**可以，核心窗口调度与交互完全通用、零配置开箱即用**：

| 能力层级 | 适用范围 | 说明 |
| :--- | :--- | :--- |
| **通用桌面调度** | **本机任意 macOS App**（VS Code、Cursor、Safari、Figma、Notion、飞书、钉钉、终端等） | 自动枚举所有带窗口的常规桌面进程并分配独立 ID，空间卡片墙、1/2/3 栏真窗等宽平铺、最小宽度学习、40pt 拖排底栏、快捷发送与中转篮全部通用 |
| **AI Agent 识别** | 内置 12 款主流匹配 + 自定义 | 预设支持 Antigravity、Claude、Codex、Cursor、Trae、OpenCode、ChatGPT、OMP 等（见 [config/agents.json](config/agents.json)），可在 UI 内自由增改 |
| **可选专属增强** | 没装则自动静默跳过 | 会话级深度摘要与本地额度读取针对 Antigravity / Claude / Codex / 微信（可选 OCR）提供额外解析；未安装的 App 自动回退通用 AX 卡片或实时画面，不会报错或出现空壳。任意其他 AI 工具（如 WorkBuddy、Cursor、Trae 等）可通过开放目录 `~/.config/macstage/quotas.d/*.json`（见 [docs/QUOTA_PROVIDERS.md](docs/QUOTA_PROVIDERS.md)）或设置页「允许用本机聚合器补全已打开 App 额度」开关自动接入顶栏额度跑马灯 |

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

# 1. 跑纯逻辑单元测试（320+ 用例）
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

延伸文档：[`docs/GLOSSARY.md`](docs/GLOSSARY.md) · [`docs/decisions/`](docs/decisions/)

---

## 跨平台规划（macOS + 独立 Windows 客户端）

MacStage 规划为 **macOS 与 Windows 各自独立原生客户端 + Rust 共享纯逻辑核心**，不在 macOS 端牺牲原生体验去做强制 UI 统一。详见 [docs/MULTIPLATFORM_ROADMAP.md](docs/MULTIPLATFORM_ROADMAP.md)。

---

## 参与贡献 / Contributing

欢迎通过 [GitHub Issues](https://github.com/daiyouliang01-bit/stage/issues) 反馈问题或通过 Pull Request 提交改进！提交前请先阅读：

- **[CONTRIBUTING.md](CONTRIBUTING.md)**：本地构建、测试命令、ADR 架构红线与 PR 提交规范；
- **[CLA.md](CLA.md)**：贡献者许可协议（由于本项目采用非商业 + 商业双重许可，合并 PR 前需在模板中勾选同意 CLA）。

---

## 开源与授权协议（个人免费 · 商用收费）

- **个人 / 教育 / 非商业组织**：遵循 **[PolyForm Noncommercial License 1.0.0](LICENSE)**，可免费查看源码、编译、修改与日常使用。
- **企业内部使用或商业产品集成**：需购买商业授权，详见 **[COMMERCIAL-LICENSE.md](COMMERCIAL-LICENSE.md)**。
