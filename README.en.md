<div align="center">

<img src="docs/images/stage.png" width="76" alt="" />

# Stage (MacStage)

**A native macOS and Windows workspace for desktop apps and AI agents**

*Bring your editor, terminal, browser and AI conversations onto one stage. Keep your code in view while you switch the window beside it.*

[简体中文](README.md) · [繁體中文](README.zh-Hant.md) · **English** · [日本語](README.ja.md)

[![macOS](https://img.shields.io/badge/macOS-14%2B%20SwiftUI%20%2B%20AppKit-000000?logo=apple&logoColor=white)](macos-app)
[![Windows](https://img.shields.io/badge/Windows-10%2F11%20Rust%20%2B%20Win32%2FDWM-0078D6?logo=windows&logoColor=white)](windows-app)
[![Rust core](https://img.shields.io/badge/Core-Rust%20%2B%20C11%20ABI-DEA584?logo=rust&logoColor=black)](core)
[![macOS CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/ci.yml/badge.svg)](https://github.com/daiyouliang01-bit/stage/actions/workflows/ci.yml)
[![Windows CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml/badge.svg)](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml)
[![Formal Proofs](https://img.shields.io/badge/Z3%20%2F%20BMC-models-16a34a)](docs/INVARIANTS_AND_PROOFS.md)
[![Property Tests](https://img.shields.io/badge/Property%20Tests-Swift%20%2B%20Rust-2563eb)](docs/BUG_TO_PROPERTY_LEDGER.md)
[![License](https://img.shields.io/badge/License-PolyForm--NC--1.0%20%7C%20Commercial-d97706)](LICENSE)

<br />

<img src="docs/images/hero-stage-workflow.gif" alt="MacStage running on macOS" width="92%" />

<sub>▲ <b>Recorded on macOS</b>　Dawn · One column with clipboard shelf → Two columns → Three columns → Dusk · Spatial overview</sub>

[Why Stage](#why) · [Gallery](#gallery) · [Mac controls](#controls) · [Window engine](#engine) · [Verification](#tests)<br />
[Install](#install) · [Architecture](#architecture) · [Privacy](#privacy) · [Contributing](#contributing) · [License](#license)

</div>

---

<a name="why"></a>

## Why Stage?

Codex is editing a file while you read an API reference. A test fails, so you want the terminal next to your code. Then another agent finishes a task.

Often, only the right side of the screen needs to change. Stage lays out real app windows in **one, two or three columns**. Keep the editor on the left, choose its neighbor from the bottom bar, or open Spatial mode to see the rest of your work.

| Workflow | What interrupts it | How Stage helps |
| :--- | :--- | :--- |
| **Debugging** | The terminal covers the line that failed | Pin the editor. Switch between logs, docs and AI chat next to it |
| **Parallel agents** | Checking each tool for progress and remaining usage | Scan available activity and local quota data, then open the relevant window to verify the result |
| **Two displays** | Documentation and monitoring share a browser but belong on different screens | Drag out the dashboard’s icon. Keep the docs in place |
| **Research** | Notes, images and links are spread across windows | Compare sources in two columns and keep copied items in the single-column shelf |

---

<a name="gallery"></a>

## Screenshots and live demos

> These captures show the Mac client. The Kyoto walkthrough below is animated. Windows setup and shortcuts have their own section.

### 1. One stage · Focus, compare or work across three columns

<table>
  <tr>
    <td width="50%" align="center" valign="top">
      <img src="docs/images/01-stage-1col-focus.jpg" alt="One column + clipboard shelf" /><br />
      <strong>One column + clipboard shelf</strong><br />
      <sub>Keep your main window open alongside copied text, images and files.</sub>
    </td>
    <td width="50%" align="center" valign="top">
      <img src="docs/images/02-stage-multi-col.jpg" alt="Three columns + a fixed-size window" /><br />
      <strong>Three columns + a fixed-size window</strong><br />
      <sub>TextEdit, Script Editor and Calculator side by side. Calculator stays centered at its own size.</sub>
    </td>
  </tr>
</table>

- **Native windows** · Type in the editor and interact with the browser directly. Each app keeps its own menus and shortcuts.
- **Layout** · Mac top and bottom bars are `44pt` high. Columns have a `6pt` gap, with `4pt` between the main window and the shelf. Minimum window sizes can reduce the number of visible columns.

### 2. Automatic adoption · From launch to the main window

<div align="center">
  <img src="docs/images/demo-auto-adopt.gif" alt="Calculator opens from outside Stage and centers in the column while the shelf stays open." width="84%" />
  <br />
  <sub>▲ Calculator opens from outside Stage and centers in the column while the shelf stays open.</sub>
</div>

**Launching from the Dock or Spotlight.** While Stage is active it looks for eligible main windows on its display. System overlays, utility panels, native full-screen windows and temporary dialogs are handled separately.

**From sign-in to the main window.** An app may destroy its small sign-in panel and create a larger window. Stage checks the new window’s identity and dimensions before reusing any size constraints.

### 3. The `44pt` top bar · AI activity, quotas and Dawn / Dusk themes

<div align="center">
  <img src="docs/images/03-dual-theme-and-topbar.jpg" alt="Top bar configurations and layout controls above, Dawn and Dusk below." width="92%" />
  <br />
  <sub>▲ Top bar configurations and layout controls above, Dawn and Dusk below.</sub>
</div>

- **Activity** · Click an update to open the corresponding window. Check the original app’s output to confirm a task completed successfully.
- **Usage** · Stage can display local usage data from tools such as Claude, Antigravity and Codex. Available fields and freshness vary by provider.
- **Quick access** · Open Finder, Downloads or the shelf. Choose a display, switch themes or open the command palette with `⌘ K`.

<details>
<summary><b>Show usage from your own tool with quotas.d</b></summary>

Open `quotas.d` from the Mac quota panel. Have a local script write a file such as `~/.stage/quotas.d/workbuddy.json`. This example shows 82% remaining in a five-hour window and 58 tokens per second.

```json
{
  "provider": "workbuddy",
  "name": "WorkBuddy",
  "windows": [{ "label": "5h", "remainingPercent": 82 }],
  "tokensPerSecond": 58
}
```

Include display data only. Keep credentials out of these files. See [quota providers](docs/QUOTA_PROVIDERS.md) for the full schema and multi-account examples.

</details>

### 4. Spatial mode · From the full overview back to work

<div align="center">
  <img src="docs/images/04-spatial-wall.jpg" alt="Dusk · Click a card to preview it. Double-click to return to Stage." width="92%" />
  <br />
  <sub>▲ Dusk · Click a card to preview it. Double-click to return to Stage.</sub>
</div>

Use **`⊞  1  2  3`** at the bottom left to switch between the overview and the three layouts. When several documents share a title, preview the cards to find the right one before returning to your layout.

---

<a name="controls"></a>

## Mac controls · Take a window off stage and bring it back

### A walk in Kyoto · The 75-second tour

<div align="center">
  <img src="docs/images/tour-en.webp" alt="Animated excerpts · Maps and Notes side by side → Drag off the bar → Bring back from another display" width="800" />
  <br />
  <sub>▲ Animated excerpts · Maps and Notes side by side → Drag off the bar → Bring back from another display</sub>
</div>

**[All 12 chapters and narration](docs/promo/tour/en.md)** · [Subtitles (.srt)](docs/promo/tour/Stage-en.srt)

### Try it with Maps and Notes

1. Open MacStage. In **System Settings → Privacy & Security → Accessibility**, allow MacStage to move and resize windows. Enable screen recording if you want live previews.
2. Open Notes and Maps. MacStage starts in Stage mode on first launch and remembers your last mode after that. If you see a grid of cards, double-click a card to enter Stage.
3. Click **2** on the bottom bar. Drag the two icons to the front of the bar. Double-click Notes to pin it first, then click Maps. Write your itinerary while checking the route.
4. Click **1** to focus on writing or **3** to add a third reference. Stage may show fewer columns if a window has a large minimum width.

**Missing a window?** Press `⌘ K` with MacStage in front or `⌃ ⌥ K` from another app. Search by app name or window title and select the result. The gestures and drag actions below are for macOS.

### Choose which windows stay on stage

Eligible windows appear on the bottom bar automatically. Stage arranges only the visible columns. You can release one document and keep another from the same app on stage.

| Goal | Action |
| --- | --- |
| Switch, pin or reorder | Click an icon to switch. Double-click to pin it first and again to unpin. Drag within the bar to reorder. |
| Release a window | Drag its icon up or out of the icon area in any direction, then let go. An arrow appears on the icon. On one display the window goes behind Stage. On multiple displays it moves to another display, preferring the one where you let go. |
| Keep it separate | Open the released window from the **macOS Dock**. It comes forward and stays outside the layout. |
| Bring it back | Click its arrow-marked icon in the **Stage bar**. From another display, you can also drag the title bar until the entire window is on the Stage display, then let go. If it won't fit, click the icon. |
| Move Stage | Drag the online count or scrolling messages on the left of the top bar to another display. You can also use the display menu on the top bar. |
| Minimize or close | Click yellow to minimize and select the window again to restore it. Click red to close the document. Another available window takes its place. |

A manual release lasts for this session. To end the layout, choose **归还全部外部窗口** (return all external windows) in the command palette. Stage tries to restore the original positions of windows it still manages.

> [!TIP]
> **One app, two windows.** Send the dashboard to a second display and leave the API docs next to your editor. The macOS Dock brings the dashboard forward. The arrow-marked Stage icon puts it back in the layout.

### Trackpad and global shortcuts

- **Clipboard shelf** · In one column, press `⌃ ⌥ S` to open the shelf on the right. Copy an address and click the pin to keep it handy. History and pins last only for the current session. Save anything important elsewhere.
- **Trackpad** · Scroll unpinned items with two fingers over the bottom bar. In Stage mode, swipe horizontally with three fingers to switch windows. If macOS switches desktops, use the arrows on the bar or the shortcuts below.
- **Spatial mode** · Click the grid at the bottom left. Click a card to preview it or double-click to enter Stage. The top bar can also show activity and local usage data for supported AI tools. See [quota providers](docs/QUOTA_PROVIDERS.md).

| Mac shortcut | Action |
| --- | --- |
| `⌃ ⌥ 1` | Spatial mode |
| `⌃ ⌥ 2` / `⌃ ⌥ 3` / `⌃ ⌥ 4` | One / two / three columns |
| `⌃ ⌥ ←` / `⌃ ⌥ →` / `⌃ ⌥ ↑` | Scroll left / right / return to the start |
| `⌃ ⌥ ,` / `⌃ ⌥ D` | Quick settings / toggle appearance |

`⌃` means Control and `⌥` means Option. If a global shortcut fails, check quick settings and macOS shortcut conflicts.

---

<a name="engine"></a>

## Window engine · Identification, layout and restoration

Calculator may have a fixed width. A terminal can resize in character cells. Some apps create a new main window after startup. Here is how the Mac client handles these differences.

| Case | Implementation | Behavior |
| :--- | :--- | :--- |
| **Launch and sign-in** | `AdoptionDecision` · `detectTiledWindowReplacement` | Distinguish main windows, panels and popups. Recheck after sign-in |
| **Minimum or fixed size** | `WindowCapabilities` · `window_capabilities_v3` | Keep sizing data by app and scale. Right-click an icon and choose “重置自适应尺寸” to reset it |
| **Duplicate titles** | `TilingWavePlanner` · `AXWindowGateway` | Group by process, preserve order within it and check identity before acting |
| **Disconnected display** | `StageLayout` · Visible bounds | Constrain the restored frame to an available display |
| **Resize refused** | `WindowRecoveryJournal` | Read back the position and size after writing. Keep unconfirmed entries for retry |

> **Why keep the first frame?** A document may move three times as you change layouts. Stage saves the original frame before the first move and keeps it across later layouts. “归还此窗口” uses that first frame. See [ADR 0006](docs/decisions/0006-borrow-and-return-windows.md).

---

<a name="tests"></a>

## Performance measurements and formal verification

**Keep the failure that led to a fix.** Suppose the bar reorders between mouse down and mouse up. A different document now sits under the pointer. A regression test must check which window was released and what happened to the other document.

| Path | Entry point | Coverage |
| :--- | :--- | :--- |
| Swift | `./scripts/test.sh` | Logic, system interaction, properties and regression examples |
| Native Mac windows | `./scripts/test.sh --native-windows` | Duplicate titles, resize refusal, partial returns and retries. Requires Accessibility |
| Z3 / bounded models | [Proof inventory](docs/INVARIANTS_AND_PROOFS.md) | Reproduce counterexamples to old rules and check fixes within model bounds |
| Rust / Win32 | [Windows CI](.github/workflows/windows.yml) | Core logic, simulated windows and native desktop checks on Windows |

> [!NOTE]
> **Historical measurements · macOS 27**　Earlier runs recorded `21–74 ms` for warm switches and a median of `187 ms` for multi-column changes. These figures describe that setup. This documentation update did not repeat the benchmarks.

[Bug-to-property ledger](docs/BUG_TO_PROPERTY_LEDGER.md) · [Test commands and prerequisites](docs/agents/commands.md)

---

<a name="install"></a>

## Quick installation and builds

### macOS · SwiftUI + AppKit

**macOS 14 or later** · Use Xcode 16 or later or the corresponding Command Line Tools. These commands build, sign and launch `/Applications/MacStage.app`. If already installed, save your work and quit MacStage first. To update, run `./scripts/build.sh --release` in the updated checkout with the same signing identity.

```bash
git clone https://github.com/daiyouliang01-bit/stage.git
cd stage
./scripts/build.sh --bootstrap --release
```

> [!TIP]
> **Updating in place.** Keep the installed `.app` bundle. Use `MACSTAGE_SIGN_ID` to select a local signing identity. Changing it may require you to grant permissions again. See [ADR 0001](docs/decisions/0001-in-place-codesign.md).

### Windows · Rust + Win32 / DWM

**Windows 10 / 11 x64** · Download `stage-windows-x64` from a successful [Windows CI run](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml). Extract the archive and open `Stage.exe`. To build locally, use the Rust MSVC toolchain from the repository root.

```powershell
cargo build --release --manifest-path windows-app/Cargo.toml
.\windows-app\target\release\Stage.exe
```

On Windows, use `Ctrl + Alt + 1` for cards, `Ctrl + Alt + 2 / 3 / 4` for one to three columns, `Ctrl + Alt + M` to switch displays and `Ctrl + Alt + R` to return windows.

<details>
<summary><b>Developer options · Tests, cross-compilation and the Windows CLI</b></summary>

Build a separate debug target and run the Swift tests on macOS.

```bash
swift build
PBT_SEED=238 ./scripts/test.sh --pure-only
```

Run the Rust tests from the repository root. The last command cross-compiles on macOS with the Rust Windows GNU target and MinGW-w64 installed.

```bash
cargo test --release --manifest-path core/Cargo.toml
cargo test --release --manifest-path windows-app/Cargo.toml
./scripts/build-windows.sh --release
```

`Stage.exe --self-test` runs self-checks and `--bench` runs benchmarks. `--restore-windows` can move windows. `--reset-capabilities` clears learned sizing data.

</details>

---

<a name="architecture"></a>

## Native clients and the Rust core

The Mac client builds its UI in SwiftUI and AppKit and controls windows through Accessibility. The Windows client uses Win32 and DWM and depends on `core/`. Layout and restoration on Mac are implemented separately in Swift. Verify each platform independently.

```mermaid
flowchart TD
  subgraph Mac["macOS · SwiftUI + AppKit"]
    M["MacStageApp / MissionStore"] --> P["PerimeterStageController"]
    P --> T["WindowTilingEngine"]
    T --> X["AXWindowGateway"]
    T --> J["WindowRecoveryJournal"]
  end
  subgraph Win["Windows · Rust + Win32 / DWM"]
    W["StageApp"] --> A["StageTiler"]
    A --> B["Win32 / DWM"]
    A --> R["StageJournal"]
  end
  subgraph Core["core / macstage-core"]
    C["Layout / Capabilities"]
    D["Journal / Window identity"]
  end
  A --> C
  R --> D
```

**Trace one click.** Follow a double-click on a document card into the layout engine. Then inspect the recovery journal to see how the window is returned.

- **macOS**　[StageViews](macos-app/Sources/StageViews.swift) → [MissionStore](macos-app/Sources/MissionStore+Stage.swift) → [PerimeterStageController](macos-app/Sources/PerimeterStageController.swift) → [WindowTilingEngine](macos-app/Sources/WindowTilingEngine.swift) → [WindowRecoveryJournal](macos-app/Sources/WindowRecoveryJournal.swift)
- **Windows**　[StageApp](windows-app/src/app.rs) → [StageTiler](windows-app/src/engine/tiler.rs) → [StageJournal](windows-app/src/engine/journal.rs) · [Rust Core](core/src/lib.rs)

[Developer guide](AGENTS.md) · [Glossary](docs/GLOSSARY.md) · [Architecture decisions](docs/decisions/README.md) · [Roadmap](docs/MULTIPLATFORM_ROADMAP.md)

---

<a name="privacy"></a>

## Privacy, permissions and local data

- **Accessibility** · MacStage uses it to read, resize and restore windows. If windows stay put, confirm access for the installed copy of MacStage.
- **Screen recording** · Features like live previews require additional access. You can skip it for basic layouts. See the [capture policy](docs/decisions/0002-no-display-capture.md).
- **Recovery** · On Mac, `Recovery/viewport-journal.json` records original window frames and identities. Keep the journal if a restore fails so pending entries remain available.

Data lives in `~/Library/Application Support/MacStage/` on Mac and `%LOCALAPPDATA%\Stage\` on Windows. The shelf keeps clipboard history while running. Check the contents and destination before sending to another app. Remove private documents, account details and messages from bug reports.

---

<a name="contributing"></a>

## Contributing

If an app keeps spilling out of its column, please [open an issue](https://github.com/daiyouliang01-bit/stage/issues). Include the app and OS versions, display arrangement, column count, steps to reproduce and the expected and observed positions. A short reproducible example is especially helpful.

[Contributing](CONTRIBUTING.md) · [Contributor agreement](CLA.md)

---

<a name="license"></a>

## Source availability and licensing

Free for personal, noncommercial use. Commercial use requires a separate license. Source is available under **PolyForm Noncommercial License 1.0.0**. See the commercial terms for company deployments and product integrations.

[Noncommercial license](LICENSE) · [Commercial licensing](COMMERCIAL-LICENSE.md)
