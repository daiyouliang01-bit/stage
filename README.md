<div align="center">

# Stage（MacStage）

**纯原生 macOS & Windows 桌面与 AI Agent 统一工作台**

*把散落在屏幕各处的真实桌面应用与 AI Agent 收进同一个零重叠舞台——开箱即用、不挑 App、丝滑切窗、100% 本地运行。*

[![macOS](https://img.shields.io/badge/macOS-14%2B%20SwiftUI%20%2B%20AppKit-000000?logo=apple&logoColor=white)](macos-app)
[![Windows](https://img.shields.io/badge/Windows-10%2F11%20Rust%20%2B%20Win32%2FDWM-0078D6?logo=windows&logoColor=white)](windows-app)
[![Shared Core](https://img.shields.io/badge/Core-Rust%20%2B%20C11%20ABI-DEA584?logo=rust&logoColor=black)](core)
[![macOS CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/ci.yml/badge.svg)](https://github.com/daiyouliang01-bit/stage/actions/workflows/ci.yml)
[![Windows CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml/badge.svg)](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml)
[![Formal Proofs](https://img.shields.io/badge/Z3%20%2F%20BMC%20Proofs-99%2F99%20Proved-16a34a)](docs/INVARIANTS_AND_PROOFS.md)
[![Property Tests](https://img.shields.io/badge/Shrinking%20PBTs-122%20Swift%20%2B%2080%20Rust%2FWin-2563eb)](docs/BUG_TO_PROPERTY_LEDGER.md)
[![License](https://img.shields.io/badge/License-PolyForm--NC--1.0%20%7C%20Commercial-d97706)](LICENSE)

<br />

<img src="docs/images/hero-stage-workflow.gif" alt="Stage 第 4 轮实机工作流演示：Apple Liquid Glass 晨光/暗夜双主题、1/2/3 栏严格等宽与空间墙 0.0pt 零漂移切换" width="92%" />

<sub>▲ <b>macOS 27 第 4 轮实机实拍（已脱敏）</b>：Apple Liquid Glass <code>Dawn 1 栏聚焦 + 中转篮</code> → <code>2 栏 / 3 栏严格等宽（双 6pt 缝隙、无边缘彩线）</code> → <code>Dusk 暗夜 3 栏</code> → <code>空间卡片墙（44pt 顶/底栏 0.0pt 零漂移锁定）</code></sub>

<br />

[为什么做 Stage](#为什么做-stage) · [真实界面与动图演示](#真实界面与动图演示) · [陌生 App 自适应引擎](#陌生-app-零配置自适应引擎) · [实测性能与工程质量](#实测性能与形式化验证) · [快速安装与构建](#快速安装与构建) · [跨平台架构](#跨平台架构macos--rust-共享核心--windows-原生客户端) · [隐私承诺](#隐私与安全承诺) · [授权协议](#开源与授权协议个人免费--商用收费)

</div>

---

> **English Summary**: **Stage (MacStage)** is a native desktop & AI Agent workspace for **macOS 14+** (SwiftUI + AppKit) and **Windows 10/11** (Rust + Win32/DWM), powered by a shared Rust `core/`. Instead of juggling overlapping windows with `⌘Tab` / `Alt+Tab`, Stage tiles **real OS windows** into strictly equal-width `1 / 2 / 3` columns (`0pt` flush outer edges, `6pt` inter-column breathing gutters, `4pt` right-drawer gap, zero colored app-edge lines) framed by symmetric **`44pt ↔ 44pt` Apple Liquid Glass** top & bottom bars (Dawn/Dusk WCAG 2.1 AA/AAA palette). Spatial Wall & Stage share a unified **`[⊞ | 1 | 2 | 3]`** bottom rail (widened strictly-monotonic App track + right-click **`Quit App`**) paired with a right-grouped **`[Finder/Explorer | Downloads]`** top-bar folder utility pill, 4-state Quota + Activity Marquee toggles, batched `AXUIElementCopyMultipleAttributeValues` IPC, instant **External-Launch Auto-Adoption** (including bounded login/splash-to-main window replacement), cross-restart SQLite `CapabilityStore`, and lossless Borrow-and-Return window restoration. Verified by **98/98 Z3 & BMC formal proofs** (**62/62** live conformance guards), **121 Swift shrinking PBTs + 80 Rust/Windows tests**, **-51.0% zero-regression Swift codebase slimming (`15,228 -> 7,462 LOC`)**, and live CI on macOS & Windows.

---

## 为什么做 Stage？

同时开着 IDE、终端、浏览器、文档、IM 和多个 AI Agent 时，传统桌面有三个反复消耗注意力的痛点：

| 痛点 | 传统桌面 (`⌘Tab` / 手动拖窗) | Stage（MacStage） |
| :--- | :--- | :--- |
| **窗口重叠与来回切焦** | 每次切窗都会遮住参考资料，手动拼分屏遇到固定宽 App（计算器、系统设置）直接互相压盖 | **1 / 2 / 3 栏严格等宽零重叠真窗**，保留外缘 `0pt` 贴边与清晰的 **`6pt` 栏间缝隙**；超宽窗口自动居中或优雅降栏 |
| **新开 App 浮窗打断心流** | 刚排好分屏，从 Dock / Spotlight 新开一个 App（或像 QQ 先弹登录窗再弹主窗），瞬间盖在工作区上错乱不堪 | **外部启动自动接管状态机（Auto-Adoption）** + **登录/启动窗替换自愈**：新开陌生 App 自动平滑入列，旧窗无夹层下沉，不压中转篮 |
| **多 Agent 进度与额度分散** | 不停点开 Claude / Antigravity / Codex / 终端确认谁跑完了、还剩多少额度 | **统一 `44pt` 右置顶栏**整合本机直读额度（含 `quotas.d` 通用扩展）与多 App 反刷屏动态跑马灯，4 档按需开关 |

---

## 真实界面与动图演示

> 以下所有截图与动图均在 **macOS 27 Retina 真机实拍**，所有个人会话与浏览页面均已做规范隐私脱敏，呈现当前最新版本（无边缘彩线、顺滑弹簧动效、右置统一 `44pt` 顶栏）的真实观感。

### 1. 统一舞台：1 栏聚焦中转篮 & 2 / 3 栏严格等宽真窗

<table>
  <tr>
    <td width="50%" align="center" valign="top">
      <img src="docs/images/01-stage-1col-focus.jpg" alt="1 栏聚焦模式与右侧中转篮" />
      <br />
      <strong>1 栏聚焦 + 右侧中转篮（44pt 对称玻璃顶/底栏 · 4pt 抽屉缝）</strong>
      <br />
      <sub>左主槽直接平铺真实 OS 窗口，右置中转篮与剪贴板支持跨窗投递；顶栏集成 <code>[访达 | 下载]</code>，底栏采用 <code>[⊞ | 1 | 2 | 3]</code> 合并加宽轨道。</sub>
    </td>
    <td width="50%" align="center" valign="top">
      <img src="docs/images/02-stage-multi-col.jpg" alt="真 3 栏严格等宽零重叠与固定尺寸居中" />
      <br />
      <strong>真 3 栏严格等宽真窗（双 6pt 列缝 · 无边缘彩线）</strong>
      <br />
      <sub>文本编辑、脚本编辑器与固定尺寸「计算器」自动等宽零重叠并排，固定尺寸窗口优雅居中，窗口边缘干净无硬框线。</sub>
    </td>
  </tr>
</table>

- **真实系统窗口，原汁原味操作**：中间不是远程渲染或伪容器，而是直接通过 macOS Accessibility / Windows Win32 `DeferWindowPos` 调度的**真实原生窗口**——所有原生快捷键、右键菜单、拖拽与输入法 100% 保留。
- **克制、顺滑的无边缘线视觉动效**：
  - 彻底移除紧贴 App 边缘的硬彩色边线，`6pt` 列缝中仅保留上下端渐隐的 `0.5pt` 中性微缝；
  - 全面采用 **Apple Liquid Glass 视觉语言**（Dawn/Dusk 全量 WCAG 2.1 AA/AAA 对比度色板 + 顶部 `1pt` 镜面折光高光边 + `20pt/22pt` 连续圆角）；切窗焦点时，顶栏磨砂玻璃内以 **GPU 原生 `RadialGradient` 环境光斑**（零离屏高斯模糊）随活动列平滑游走，底栏采用**液态滑移玻璃胶囊**连续过渡；
  - 切换列数或切入舞台时通过 **`12pt` 连续圆角无边框平滑过渡幕**衔接，告别生硬闪切。

---

### 2. 新开陌生 App 即时自动接管（告别浮窗错乱）

<div align="center">
  <img src="docs/images/demo-auto-adopt.gif" alt="外部冷启动计算器自动接管并居中入列动图演示" width="84%" />
  <br />
  <sub>▲ <b>真机实拍动图</b>：1 栏舞台正聚焦文档且右侧中转篮展开，从外部冷启动「计算器」后，Stage 在 <code>0.69s</code> 内自动接管并居中落槽，原窗口无夹层退居背景后，右侧中转篮丝毫不被遮挡，底栏玻璃胶囊同步丝滑滑向新 App。</sub>
</div>

- **零错乱自动接管 FSM（`AdoptionDecision`）**：无论是从 Dock、Spotlight、终端还是快捷方式新开的陌生 App，只要落在舞台所在屏幕，立即自动编入当前槽位并下沉被顶替窗口（`computeBackdropZOrderAction` 零夹层 Z 序修复），同时豁免 Spotlight / 输入法 / 系统悬浮窗与工具面板（`AXFloatingWindow` / `AXPopover`）。
- **首次打开的登录/启动窗替换自愈（`BUG-101`）**：针对 QQ（NTQQ）、微信、飞书、Steam、IntelliJ 等“首次启动先弹 `320×448` 固定登录/启动窗 → 登录后销毁并新建 `820×580` 主窗”的陌生 App：
  - `detectTiledWindowReplacement` 实时感知 `wid_login → wid_main` 主窗替换，绝不把新主窗误判为子弹窗；
  - `WindowCapabilities.reconciledWithLiveWindowSize` 自动丢弃被登录小窗污染的旧尺寸缓存，立刻按新主窗全尺寸自适应铺满；
  - 对改壳 Electron（`*Helper (Renderer).app` / `app.asar`）自动识别并兜底防逃逸（`detectOutOfSlotMainWindow`），即使渲染器启动 2 秒后自行居中也不会压进中转篮。

---

### 3. 统一 `44pt` 右置顶栏（四档自由组合）& Dawn / Dusk 双主题

<div align="center">
  <img src="docs/images/03-dual-theme-and-topbar.jpg" alt="统一 44pt 右置顶栏四档开关与 Dawn/Dusk 双主题对比" width="92%" />
  <br />
  <sub>▲ <b>上</b>：Apple Liquid Glass 统一 <code>44pt</code> 顶栏四档组合（集成右置 <code>[访达 | 下载]</code>）与对称 <code>44pt</code> 合并加宽底栏（<code>[⊞ | 1 | 2 | 3]</code>）；<b>下</b>：Dawn 晨光真 3 栏舞台与 Dusk 暗夜空间墙实拍对比，上下两栏像素级对齐、切换零漂移。</sub>
</div>

- **空间与舞台双模式合并、顶栏聚焦高频目录**：原顶栏 `[空间 | 舞台]` 迁移合并到底栏左侧统一四态切换器 **`[⊞ | 1 | 2 | 3]`**（空间与舞台共享同宽对称 `44pt` 底栏）；顶栏右侧原位升级为 **`[访达 | 下载]`** 目录工具胶囊（一键唤起访达/常用目录 + Liquid Glass 下载弹窗，支持 `realpath` 防符号链接逃逸校验、一键打开/在访达显示/加入中转篮），与 `[中转篮 · 采集 · 书签耳 · Agent · 任务 · 多屏 · 主题 · ⌘K · 设置]` 整齐右置；左侧至中部留给**实时订阅额度条**与**多 App 通用动态跑马灯**（4 档按需开关）。
- **零配置通用额度 + 反刷屏跑马灯**：
  - 直读本机 Claude / Antigravity / Codex 状态，并原生支持开放目录 `~/.stage/quotas.d/*.json`（兼容比例、余额、信用点、`rate_limits`、`tok/s` 等多形态 Schema，详见 [docs/QUOTA_PROVIDERS.md](docs/QUOTA_PROVIDERS.md)）；
  - 跑马灯支持任意陌生 App 的窗口标题变化、Dock 角标与 `quotas.d` 状态钩子，内置 30 秒合并去重 + 轮询防饿死调度，悬停即停、点击直达对应 App。

---

### 4. 空间模式 · 全局卡片墙（总览与舞台一键无缝切换）

<div align="center">
  <img src="docs/images/04-spatial-wall.jpg" alt="Dusk 暗夜空间模式全局卡片墙（已隐私脱敏）" width="92%" />
  <br />
  <sub>▲ <b>空间模式（Dusk 暗夜 · 已脱敏）</b>：与舞台共享完全相同的 <code>44pt</code> Liquid Glass 顶栏（<code>[访达 | 下载]</code>）与常驻 <code>44pt</code> 合并底栏（<code>[⊞ | 1 | 2 | 3]</code>，<code>⊞</code> 高亮），切换 <code>空间 ⇄ 1/2/3</code> 整体窗口大小位置 <code>0.0pt</code> 零漂移，支持「原生 / 实景」与「自动排布 / 手动」。</sub>
</div>

---

## 陌生 App 零配置自适应引擎

Stage **不是只为作者电脑定制的玩具**，而是面向所有用户、所有陌生桌面应用的通用引擎：

| 核心能力 | 实现机制 | 带来的实际体验 |
| :--- | :--- | :--- |
| **跨重启持久化能力画像** | SQLite `window_capabilities_v3`（Windows 为 `%LOCALAPPDATA%\Stage\capabilities.json`），按 `(entity/bundle, displayScaleMilli)` 分桶隔离、LRU 256 条、30 天 TTL、坏 JSON 自愈 | 任何固定尺寸（计算器）、固定最小宽（系统设置 `740pt`）、锁宽高比或终端字符网格窗口，学习一次后**重启依然一步到位、零回弹振荡**（Lyapunov `<=3` 步严格收敛） |
| **多窗口非劫持 & 句柄缓存** | 动态绑定 `_AXUIElementGetWindow` + PID/TTL 校验 LRU 缓存 + 改壳 Electron/CEF/Qt 自动识别 + macOS 27 `pid == -1` 孤立窗恢复 | 同 App 多个无标题/同名窗口（如两个 `TextEdit` 或两个 `Terminal`）绝不互相抢窗，独立编入不同列 |
| **极速并发平铺波次** | `TilingWavePlanner` 按不同 PID 并发、同 PID 严格 FIFO 串行 + **0-IPC 稳态快速跳过**（`<=1.5pt` 吸收系统取整、绝不侵蚀 `6pt` 列缝）+ 邻窗后台预热 | 3 栏多窗来回切焦无需等待慢 App 拖累整批窗口，热切换低至 **`21–74ms`** |
| **最小化 / 隐藏 / 原生全屏无损借还** | 借还日志记录原始正常坐标 + `wasMinimized` / `wasHidden`（Windows 额外记录 `GetWindowPlacement` 正常坐标与最大化态）；遇 macOS 原生全屏自动礼让不破坏 Space | 切到最小化/隐藏的陌生窗口自动唤醒入列，退出舞台或右键「归还此窗口」精确还原原位置与最小化状态，崩溃重启亦可按日志恢复 |
| **`44pt` 全宽对称底栏（空间/舞台统一）** | 顶/底栏严格 **`44pt ↔ 44pt`** 等宽对称；左侧 **`[⊞ \| 1 \| 2 \| 3]`** 一键合并切换空间与 1/2/3 栏；加宽严格单调 App 轨道（无滚动隐藏滑块，占宽达 75%–87%）；单击液态滑移聚焦 · 双击置顶 · 自由拖拽 · **右键菜单**（置顶 / 备注 / 重置自适应尺寸 / 归还单窗 / 破坏性安全**「退出 App」**） | 空间墙与多栏舞台无缝一体，底栏不拥挤、随时可安全释放账本并优雅退出目标 App；绝不修改系统 Dock 配置 |

---

## 实测性能与形式化验证

Stage 坚持两条工程铁律：**修复的每一个真实漏洞都固化为带最小反例收缩的属性测试（PBT）**；**每一条关键几何、并发与状态机不变量都经过 Z3 SMT 求解器或有界模型检验（BMC）形式化证明**。

| 验证维度 | 实测结果 | 覆盖范围与细节 |
| :--- | :--- | :--- |
| **macOS Swift 测试套件** | **`407` 单元 + `122` 收缩属性测试全绿（0 警告）** | 全覆盖 `BUG-001`–`BUG-110`（`44` 核心 PBT + `78` 全模块系统 PBT，多随机种子 500 轮零失败，详见 [BUG_TO_PROPERTY_LEDGER.md](docs/BUG_TO_PROPERTY_LEDGER.md)） |
| **Z3 / BMC 形式化证明** | **`99 / 99 PROVED`（0 未解决反例）** | 覆盖 `44pt` 8 档 DPI 精确像素、空间⇄舞台外壳与上下栏零跳变、单调加宽底栏、4 态模式双射、652 对跨端 WCAG 2.1 sRGB 对比度、有界自愈终止、`realpath` 防逃逸与 **63/63 源码一致性守卫**（见 [INVARIANTS_AND_PROOFS.md](docs/INVARIANTS_AND_PROOFS.md)） |
| **Rust 核心 & Windows 端** | **核心 `50/50` + Win `30/30` + 自检 `22/22` 全绿** | `RUSTFLAGS="-D warnings"` 零警告；GitHub Actions `windows-latest` 真机执行 MSVC 编译、自检、基准测试与 Win32 GUI 4 阶段冒烟测试 |
| **极简源码 & 运行时优化** | **Swift 核心源码净减 `51.0%`（`15,228 -> 7,462 LOC`）** | `53 -> 41` 文件零功能回归；多属性批量 AX IPC（单窗 `7-8 -> 1`）、消除双路 `1.5s` 轮询、有界 `128/30s` 异步图标缓存、空闲零唤醒捕获与跑马灯 |
| **macOS 27 真机响应实测** | **热切 `21–74ms` · 多栏中位 `187ms`（最快 `27ms`）** | 外部冷启自动接管：系统设置 `1.58s`、计算器 `0.69s`、预览 `0.52s`；`verify_stage.py --stranger-apps` 与默认 E2E 双套 `EXIT 0` |
| **资源占用与泄漏实测** | **后台静默 CPU `0.1%–1.7%` · 内存 `~76–107 MB` · `0` 泄漏** | 失焦自动停流/卸载动画；5 秒连续遥测 `FDs 228/228/228`、线程与端口零增长 |

---

## 快速安装与构建

### macOS（macOS 14.0+ · Apple Silicon / Intel）

**环境依赖**：macOS 14.0+、Xcode 16+ 或 Xcode Command Line Tools（Swift 6）。

```bash
# 1. 克隆仓库
git clone https://github.com/daiyouliang01-bit/stage.git
cd stage

# 2. 运行全量单元测试 + 121 条收缩属性测试（覆盖 BUG-001..109，0 警告）
./scripts/test.sh

# 3. 首次构建安装到 /Applications/MacStage.app 并启动
./scripts/build.sh --bootstrap

# 4. 日常开发修改后：原地替换二进制并重签重启（保留系统辅助功能/录屏权限）
./scripts/build.sh
```

> [!TIP]
> **免重复勾选辅助功能权限技巧（[ADR-0001](docs/decisions/0001-in-place-codesign.md)）**：
> 在「钥匙串访问」创建一个本地自签名代码签名证书，将名称或 SHA-1 写入 `.env.local`（已被 `.gitignore` 忽略）：
> ```bash
> echo 'MACSTAGE_SIGN_ID="你的本地证书名称或SHA1"' > .env.local
> ```
> 之后每次运行 `./scripts/build.sh` 会自动原地重签，macOS 不会反复吊销辅助功能权限。

> [!NOTE]
> **增量构建与自动化验证**：
> ```bash
> # 运行 Z3 / BMC 98 条形式化证明（要求 0 未解决反例）
> formal/.venv/bin/python formal/verify_invariants.py --require-zero-counterexamples
>
> # 运行真机端到端多栏与陌生 App 验收
> python3 scripts/verify_stage.py --stranger-apps --max-apps 10
> python3 scripts/verify_stage.py
> ```

---

### Windows（Windows 10 / 11 x64 · 原生 Rust + Win32 / DWM）

**方式 A：直接下载 GitHub Actions 构建产物**
前往 [Windows CI Workflows](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml) 下载最新绿灯 Run 中的 `stage-windows-x64` 便携包（解压运行 `Stage.exe` 即可，支持 `--self-test`、`--bench`、`--restore-windows`、`--reset-capabilities`）。

**方式 B：在 Windows 本机或 macOS 上交叉编译**
```bash
# 在 Windows (MSVC) 上直接运行测试并编译 Release
cargo test --release --manifest-path core/Cargo.toml
cargo test --release --manifest-path windows-app/Cargo.toml
cargo build --release --manifest-path windows-app/Cargo.toml

# 在 macOS 上一键交叉编译 Windows x64 Stage.exe + 便携 ZIP（需 brew install mingw-w64）
./scripts/build-windows.sh --release
# 产物位置：build/windows/Stage.exe 与 build/windows/Stage-windows-x64.zip
```

---

## 跨平台架构（macOS + Rust 共享核心 + Windows 原生客户端）

Stage 不做牺牲体验的跨端套壳，而是采用 **双端纯原生 UI/窗口引擎 + Rust 共享核心算法** 的分层架构：

```mermaid
flowchart TD
  subgraph Core["Rust 共享纯逻辑核心 · core/ (macstage-core + C11 ABI)"]
    L["StageLayout<br/>0pt 贴边 / 6pt 列缝 / 4pt 抽屉缝"]
    C["WindowCapabilities & CapabilityStore<br/>Lyapunov 零振荡学习 / 缩放分桶 / 网格与宽高比"]
    Q["QuotaParser & QuotaMatcher & Marquee<br/>多目录模糊额度 / 6 级无碰撞匹配 / 反刷屏调度"]
    J["BorrowJournal & TilingWavePlanner<br/>借还双射状态机 / 按 PID 并发波次 / 自动接管 FSM"]
  end

  subgraph Mac["macOS 原生客户端 · macos-app/ (SwiftUI + AppKit)"]
    MApp["MacStageApp + MissionStore<br/>独立遥测/动态子状态（零重绘风暴）"]
    MPerim["PerimeterStageController<br/>44pt [访达|下载] 顶栏 / 44pt [⊞|1|2|3] 底栏 / 零夹层 Z 序"]
    MTile["WindowTilingEngine + AXWindowGateway<br/>批量 AX IPC / 0-IPC 跳过 / 有界登录窗替换自愈"]
    MApp --> MPerim --> MTile
  end

  subgraph Win["Windows 原生客户端 · windows-app/ (Rust + Win32 / DWM)"]
    WApp["Stage.exe + WinEventGuardian<br/>外部新开接管 / UIPI 提权豁免 / UWP 识别"]
    WChrome["Win32 Perimeter Chrome<br/>Liquid Glass WCAG / 44pt [Explorer|Downloads] + 44pt [⊞|1|2|3] 底栏"]
    WTile["Atomic DeferWindowPos Tiler<br/>混合 DPI 100%-300% 物理对齐 / 阴影边框补偿"]
    WApp --> WChrome --> WTile
  end

  Core -. "算法等价 + Z3/BMC 98 项证明" .-> Mac
  Core --> Win
```

延伸技术文档：
- [形式化不变量与 Z3/BMC 证明清单 (`docs/INVARIANTS_AND_PROOFS.md`)](docs/INVARIANTS_AND_PROOFS.md)
- [109 个历史漏洞 → 收缩属性测试台账 (`docs/BUG_TO_PROPERTY_LEDGER.md`)](docs/BUG_TO_PROPERTY_LEDGER.md)
- [通用本地额度接入指南 (`docs/QUOTA_PROVIDERS.md`)](docs/QUOTA_PROVIDERS.md)
- [跨平台演进架构 (`docs/MULTIPLATFORM_ROADMAP.md`)](docs/MULTIPLATFORM_ROADMAP.md) · [术语表 (`docs/GLOSSARY.md`)](docs/GLOSSARY.md) · [架构决策记录 (`docs/decisions/`)](docs/decisions/)

---

## 隐私与安全承诺

- **100% 本地运行，零自有服务器**：无账号登录、无遥测上报、无本地监听端口；所有状态与能力学习缓存仅保存在本机（macOS 位于 `~/Library/Application Support/MacStage/`，Windows 位于 `%LOCALAPPDATA%\Stage\`）。
- **绝不触碰密钥与 Token**：额度监控只读取本机状态文件或用户手动放入 `quotas.d/*.json` 的公开百分比/余额字段，不读取任何 API Key、Cookie 或 OAuth 凭据。
- **最小权限边界**：
  - **辅助功能权限（必需）**：用于读取标准窗口边界与无损平铺/归还外部真实窗口（见 [ADR-0006](docs/decisions/0006-borrow-and-return-windows.md)）；
  - **屏幕录制权限（可选）**：仅在空间模式开启「实景画面」或自绘聊天软件 OCR 摘要时使用，日常严禁整屏捕获（见 [ADR-0002](docs/decisions/0002-no-display-capture.md)）；
  - 仅在用户主动开启可选代理延迟探测时，才会向 `https://www.gstatic.com/generate_204` 发送不携带任何数据的轻量 `204` 探针。

---

## 参与贡献 / Contributing

欢迎提交 [GitHub Issue](https://github.com/daiyouliang01-bit/stage/issues) 反馈适配问题（附 App 名称与系统版本即可）或通过 Pull Request 参与共建。提交前请参阅：
- **[CONTRIBUTING.md](CONTRIBUTING.md)**：本地构建、测试命令、ADR 架构规范与 PR 提交流程；
- **[CLA.md](CLA.md)**：贡献者许可协议。

---

## 开源与授权协议（个人免费 · 商用收费）

- **个人 / 教育 / 非商业组织**：遵循 **[PolyForm Noncommercial License 1.0.0](LICENSE)**，可免费查看源码、编译、修改与日常使用。
- **企业内部部署或商业产品集成**：需购买商业授权，详见 **[COMMERCIAL-LICENSE.md](COMMERCIAL-LICENSE.md)**。
