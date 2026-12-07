# 参与贡献 / Contributing to MacStage

感谢关注并支持 **MacStage**！无论你是修复一个细节问题、补充纯逻辑单元测试，还是参与跨平台路线图建设，都欢迎通过 Issue 和 Pull Request 一起完善这个桌面工作台。

---

## 一、欢迎贡献的方向

- **macOS 原生体验与缺陷修复**：修复 SwiftUI / AppKit 交互问题、优化窗口调度性能或动画细节；
- **纯逻辑单元测试**：为 `macos-app/Sources/` 中的纯逻辑算法补充与完善边界测试用例（`macos-app/Tests/`）；
- **AI 工具本地额度接入与文档**：为各类 AI 工具补充只读本地额度解析示例、规范与 `quotas.d` 模板（见 [docs/QUOTA_PROVIDERS.md](docs/QUOTA_PROVIDERS.md)）；
- **跨平台演进**：参与 Rust 共享纯逻辑核心（`core/`）设计与独立 Windows 原生客户端原型建设（见 [docs/MULTIPLATFORM_ROADMAP.md](docs/MULTIPLATFORM_ROADMAP.md)）；
- **文档完善**：补充多语言说明、架构设计决策（ADR）与使用指南。

---

## 二、协作流程（PR 工作流）

> **请勿直接向 `main` 分支 push 代码**，`main` 分支已启用保护规则（必须通过 Pull Request 审查与 CI 检查）。

1. **获取代码并创建工作分支**：
   - **社区贡献者（Public 仓库）**：点击仓库右上角 **Fork** 到自己的 GitHub 账号下再克隆：
     ```bash
     git clone https://github.com/<你的用户名>/stage.git
     cd stage
     git remote add upstream https://github.com/daiyouliang01-bit/stage.git
     git checkout -b feat/your-feature-name
     ```
   - **受邀协作者**：直接克隆主仓库后新建功能分支（如 `feat/xxx`、`fix/xxx`、`docs/xxx`）。
2. **编写代码与单元测试**：保持改动聚焦单一目标，遵循下方 ADR 与隐私红线。
3. **本地验证通过后提交并推送到你的分支**。
4. **发起 Pull Request 到 `daiyouliang01-bit/stage` 的 `main` 分支**：按 PR 模板填写改动说明、验证命令输出，并勾选底部的 **CLA 同意复选框**。
5. 等待自动化检查 **`Pure Logic Tests & Swift Build`** 通过及维护者 `@daiyouliang01-bit` Review 后合并。

---

## 三、本地构建与验证指南

### 环境要求
- macOS 14.0+（Apple Silicon `arm64`）
- Xcode 16+ 或 Xcode Command Line Tools（Swift 6 / macOS SDK）
- 若仅安装 Command Line Tools 且默认 SDK 缺少 `SwiftUIMacros`，可通过 `MACSTAGE_SDK` 或指定稳定 SDK 构建：
  ```bash
  cd macos-app && SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk swift build --build-system native
  ```

### 常用验证命令
```bash
# 1. 运行全量纯逻辑单元测试（提交前必跑）
./scripts/test.sh

# 2. 增量构建目标检查
cd macos-app && swift build

# 3. 首次安装或日常原地重签重启 /Applications/MacStage.app
./scripts/build.sh --bootstrap   # 仅首次创建 .app 时使用
./scripts/build.sh               # 日常开发请始终原地重签

# 4. 涉及统一舞台 / 窗口平铺 / 栏数切换改动时，运行真机端到端验证
python3 scripts/verify_stage.py
```

> **提示**：日常调试如需保留 macOS「辅助功能」授权，请勿手动删除 `/Applications/MacStage.app`，可在被 `.gitignore` 忽略的 `.env.local` 中写入 `MACSTAGE_SIGN_ID="你的自签名证书名或SHA1"` 配合 `./scripts/build.sh` 原地重签。

---

## 四、必读架构红线（ADR）

MacStage 在窗口置顶、辅助功能授权与非激活面板上踩过大量 macOS 系统坑，改动相关模块前请务必先阅读 [docs/decisions/README.md](docs/decisions/README.md)：

| ADR | 核心铁律 | 影响范围 |
| :--- | :--- | :--- |
| [ADR-0001](docs/decisions/0001-in-place-codesign.md) | **原地重签，绝不删建 `.app`**，防止辅助功能 TCC 授权失效 | `scripts/build.sh` |
| [ADR-0002](docs/decisions/0002-no-display-capture.md) | **禁止整屏截图**，杜绝触发系统录屏隐私弹窗 | `DebugHarness.swift`、`PerimeterStageController` |
| [ADR-0003](docs/decisions/0003-raising-external-windows.md) | **外部窗口置顶与背景窗锚定规则** | `WindowTilingEngine`、`PerimeterStageController` |
| [ADR-0004](docs/decisions/0004-nonactivating-panels-first-mouse.md) | **四周非激活浮动面板与首次点击直达** | `FirstMouseHostingView`、`StageFloatingPanel` |
| [ADR-0005](docs/decisions/0005-multi-display-coordinates.md) | **多显示器坐标系与舞台屏幕锁定** | `pinnedStageScreen`、`performAXTilingBatch` |
| [ADR-0006](docs/decisions/0006-borrow-and-return-windows.md) | **外部窗口借用与退出/切换归还原位** | `WindowTilingEngine`、`MissionStore+Peek` |

---

## 五、隐私与安全红线

- **严禁提交任何敏感信息**：个人绝对路径（如本机主目录路径）、真实私人邮箱、API Key / OAuth Token、Cookie、签名证书指纹、`.env.local`、`data/macstage.db`、`docs/promo/*.mp4` 一律不得出现在 commit 或 PR 截图/日志中。
- **严禁读取外部 App 账号凭据**：任何额度探测或状态增强都必须遵守纯本地只读与零密钥读取原则（见 [docs/QUOTA_PROVIDERS.md](docs/QUOTA_PROVIDERS.md)）。

---

## 六、代码风格与提交规范

- **Conventional Commits**：提交信息请使用 `feat:`、`fix:`、`refactor:`、`test:`、`docs:`、`chore:` 前缀，简明说明意图。
- **可测性优先**：新增业务或调度算法应尽量与 AppKit / SwiftUI 状态解耦，抽离为纯 Swift 函数并在 `macos-app/Tests/` 中补充单元测试。
- **CI 门禁**：所有 PR 会自动触发 `.github/workflows/ci.yml`，必须通过 **`Pure Logic Tests & Swift Build`** 检查项。

---

## 七、双重许可与 CLA

MacStage 采用 **[PolyForm Noncommercial License 1.0.0](LICENSE)** 与 **[COMMERCIAL-LICENSE.md](COMMERCIAL-LICENSE.md)** 双重许可。为确保项目可持续维护与合法对外授权，所有被合并的 PR 必须同意 **[CLA.md](CLA.md)**（直接在 PR 模板底部的确认框勾选即可）。

---

## English Summary

1. **Workflow**: Fork `https://github.com/daiyouliang01-bit/stage`, create a feature branch (`feat/...` or `fix/...`), and open a Pull Request targeting `main`. Direct pushes to `main` are restricted.
2. **Verify Locally**: Run `./scripts/test.sh` and `cd macos-app && swift build` (plus `./scripts/build.sh` & `python3 scripts/verify_stage.py` for window/stage changes). All PRs must pass the **`Pure Logic Tests & Swift Build`** GitHub Actions check.
3. **Architecture & Privacy**: Read [docs/decisions/README.md](docs/decisions/README.md) (especially ADR-0001, 0002, 0004, 0006) before modifying window tiling or panel logic. Never commit local user paths, real emails, API tokens, certificates, `.env.local`, or `*.db` files.
4. **CLA**: MacStage is dual-licensed. Before your PR can be merged, please review and accept [CLA.md](CLA.md) using the checkbox in the PR template.
