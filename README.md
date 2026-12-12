<div align="center">

<img src="docs/images/stage.png" width="76" alt="" />

# Stage

**固定一扇窗口，随时切换旁边的内容。**

Stage 把桌面应用排成一至三栏。左边写代码，右边切换 AI 对话、文档和终端。

**简体中文** · [繁體中文](README.zh-Hant.md) · [English](README.en.md) · [日本語](README.ja.md)

[**安装与更新**](#install)　·　[图文教程](docs/promo/tour/zh-Hans.md)　·　[构建与测试](docs/agents/commands.md)　·　[反馈问题](https://github.com/daiyouliang01-bit/stage/issues)

<sub>macOS 14+　·　Windows 10 / 11 x64</sub>

<img src="docs/images/tour-zh-Hans.webp" alt="在两栏间切换、移出地图窗口，再从副屏拖回" width="800" />

<sub>Mac 操作示意 · 从底栏拖出窗口，再把它接回来</sub>

</div>

## 看看真实界面

写代码时，双击底栏里的编辑器图标，把它固定在首位。等 AI 修改代码时，点浏览器查文档。等它完成后，点回 AI 对话，编辑器仍留在左边。

![MacStage 实机画面，展示分栏、明暗外观和空间模式](docs/images/hero-stage-workflow.gif)

## 用地图和备忘录试一次

1. 打开 MacStage，在「系统设置 → 隐私与安全性 → 辅助功能」里允许它调整窗口。需要实景预览时，再开启屏幕录制权限。
2. 打开地图和备忘录。首次使用默认进入舞台，已有用户沿用上次的模式。若看到卡片墙，双击一张卡片回到舞台。
3. 点击底栏 **2**，把两个窗口图标拖到栏内最前面。双击备忘录图标把它固定在首位，再点地图。此时可以边查路线边写行程。
4. 只想写作时点 **1**。需要同时看第三份资料时点 **3**。遇到不能缩小的应用，Stage 可能减少显示的栏数。

**找不到窗口？** 在 MacStage 内按 `⌘ K`，或从其他应用按 `⌃ ⌥ K`，输入应用名或窗口标题并选择。下文的触控板操作和拖出接回适用于 macOS。

## 决定哪些窗口留在舞台

符合条件的普通窗口默认出现在底栏，只有当前可见的栏位参与排版。你可以单独释放一份文稿，同一应用里的其他文稿仍由 Stage 管理。

| 想做什么 | 操作 |
| --- | --- |
| 切换或固定 | 单击图标切换，双击固定到首位，再双击取消。按住图标在栏内拖动可排序。 |
| 临时移出 | 按住底栏图标，向上或向其他方向拖出图标区再松手。图标保留并带箭头。单屏时窗口退到舞台后方，多屏时优先移到松手所在的另一块屏幕。 |
| 继续独立使用 | 在 **macOS 程序坞**中打开已释放的窗口。Stage 不会因这次激活把它排回来。 |
| 重新接管 | 点 **Stage 底栏**上带箭头的图标。多屏时也可按住标题栏，等整扇窗口进入舞台所在屏幕后再松手。窗口太大时直接点图标。 |
| 移动整个舞台 | 拖动顶栏左侧在线人数或滚动消息区，到目标屏幕后松手。也可以用顶栏的显示器菜单。 |
| 暂时收起或关闭 | 黄色按钮最小化，重新选择可恢复。红色按钮关闭文稿，有其他可用窗口时会补位。要暂时独立使用，请拖出图标。 |

手动释放只在当前会话内有效。想结束排版时，在命令面板中选择「归还全部外部窗口」。Stage 会尝试把仍在管理的窗口放回原位。

## 从一扇窗口到整个桌面

- **单栏中转篮** · 按 `⌃ ⌥ S` 展开右侧中转篮。复制地址后，点图钉可以临时保留。历史和固定项只保留到本次会话结束，重要内容请另存。
- **触控板** · 在底栏双指滚动未固定的栏位。在舞台模式下，三指左右滑动切换相邻窗口。如果系统切换了桌面，可改用底栏箭头或下方快捷键。
- **空间模式** · 点击底栏左侧网格查看卡片墙，单击预览，双击进入舞台。使用 AI 工具时，顶栏可显示已识别的活动和本机额度，详见[额度接入](docs/QUOTA_PROVIDERS.md)。

![单栏编辑和右侧中转篮](docs/images/01-stage-1col-focus.jpg)

| Mac 快捷键 | 用途 |
| --- | --- |
| `⌃ ⌥ 1` | 空间模式 |
| `⌃ ⌥ 2` / `⌃ ⌥ 3` / `⌃ ⌥ 4` | 单栏 / 双栏 / 三栏 |
| `⌃ ⌥ ←` / `⌃ ⌥ →` / `⌃ ⌥ ↑` | 向左 / 向右滚动底栏，或回到最前 |
| `⌃ ⌥ ,` / `⌃ ⌥ D` | 快捷设置 / 切换外观 |

`⌃` 是 Control，`⌥` 是 Option。若全局快捷键没有响应，检查快捷设置中的开关和系统按键冲突。

<a name="install"></a>

## 安装与更新

**macOS 14 或更高版本** · 使用 Xcode 16 或更新版本，或配套的命令行工具。下面的命令会构建、签名并启动 `/Applications/MacStage.app`。如果已安装，先保存工作并正常退出。更新时在现有仓库运行 `./scripts/build.sh --release`，保持签名身份一致。

```bash
git clone https://github.com/daiyouliang01-bit/stage.git
cd stage
./scripts/build.sh --bootstrap --release
```

**Windows 10 / 11 x64** · 在 [Windows CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml) 成功的运行中下载 `stage-windows-x64`，解压后运行 `Stage.exe`。也可在仓库根目录用 Rust MSVC 工具链构建。

```powershell
cargo build --release --manifest-path windows-app/Cargo.toml
.\windows-app\target\release\Stage.exe
```

Windows 上按 `Ctrl + Alt + 1` 查看卡片，按 `Ctrl + Alt + 2 / 3 / 4` 选择一至三栏，按 `Ctrl + Alt + M` 换屏，按 `Ctrl + Alt + R` 归还窗口。

## 数据、开发与许可

macOS 数据目录为 `~/Library/Application Support/MacStage/`，Windows 为 `%LOCALAPPDATA%\Stage\`。中转篮在运行时记录剪贴板历史。投递到其他应用前，请核对目标窗口和内容。反馈问题时请隐去文稿、账号和消息。

[开发入口](AGENTS.md) · [窗口恢复机制](docs/decisions/0006-borrow-and-return-windows.md) · [属性测试](docs/BUG_TO_PROPERTY_LEDGER.md) · [验证边界](docs/INVARIANTS_AND_PROOFS.md) · [参与贡献](CONTRIBUTING.md) · [贡献者协议](CLA.md)

个人非商业使用免费，商业用途需另行授权。

[非商业许可](LICENSE) · [商业授权](COMMERCIAL-LICENSE.md)
