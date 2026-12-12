<div align="center">

<img src="docs/images/stage.png" width="76" alt="" />

# Stage

**Keep one window in place. Switch what’s beside it.**

Stage arranges your apps in one to three columns. Write code on the left and switch between AI chat, docs and a terminal on the right.

[简体中文](README.md) · [繁體中文](README.zh-Hant.md) · **English** · [日本語](README.ja.md)

[**Install and update**](#install)　·　[Walkthrough](docs/promo/tour/en.md)　·　[Build and test](docs/agents/commands.md)　·　[Report an issue](https://github.com/daiyouliang01-bit/stage/issues)

<sub>macOS 14+　·　Windows 10 / 11 x64</sub>

<img src="docs/images/tour-en.webp" alt="Two windows side by side, then Maps moves out and returns from a second display" width="800" />

<sub>Mac illustration · Drag a window off the bar and bring it back</sub>

</div>

## Stage on a Mac

Double-click your editor’s icon on the bottom bar to pin it first. While your AI assistant edits code, click the browser to check the docs. Switch back to the chat when it finishes. Your editor stays on the left.

![MacStage in use with different layouts, light and dark appearances, and Spatial mode](docs/images/hero-stage-workflow.gif)

## Try it with Maps and Notes

1. Open MacStage. In **System Settings → Privacy & Security → Accessibility**, allow MacStage to move and resize windows. Enable screen recording if you want live previews.
2. Open Notes and Maps. MacStage starts in Stage mode on first launch and remembers your last mode after that. If you see a grid of cards, double-click a card to enter Stage.
3. Click **2** on the bottom bar. Drag the two icons to the front of the bar. Double-click Notes to pin it first, then click Maps. Write your itinerary while checking the route.
4. Click **1** to focus on writing or **3** to add a third reference. Stage may show fewer columns if a window has a large minimum width.

**Missing a window?** Press `⌘ K` with MacStage in front or `⌃ ⌥ K` from another app. Search by app name or window title and select the result. The gestures and drag actions below are for macOS.

## Choose which windows stay on stage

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

## From one window to the whole desktop

- **Clipboard shelf** · In one column, press `⌃ ⌥ S` to open the shelf on the right. Copy an address and click the pin to keep it handy. History and pins last only for the current session. Save anything important elsewhere.
- **Trackpad** · Scroll unpinned items with two fingers over the bottom bar. In Stage mode, swipe horizontally with three fingers to switch windows. If macOS switches desktops, use the arrows on the bar or the shortcuts below.
- **Spatial mode** · Click the grid at the bottom left. Click a card to preview it or double-click to enter Stage. The top bar can also show activity and local usage data for supported AI tools. See [quota providers](docs/QUOTA_PROVIDERS.md).

![Single-column layout with the clipboard shelf](docs/images/01-stage-1col-focus.jpg)

| Mac shortcut | Action |
| --- | --- |
| `⌃ ⌥ 1` | Spatial mode |
| `⌃ ⌥ 2` / `⌃ ⌥ 3` / `⌃ ⌥ 4` | One / two / three columns |
| `⌃ ⌥ ←` / `⌃ ⌥ →` / `⌃ ⌥ ↑` | Scroll left / right / return to the start |
| `⌃ ⌥ ,` / `⌃ ⌥ D` | Quick settings / toggle appearance |

`⌃` means Control and `⌥` means Option. If a global shortcut fails, check quick settings and macOS shortcut conflicts.

<a name="install"></a>

## Install and update

**macOS 14 or later** · Use Xcode 16 or later or the corresponding Command Line Tools. These commands build, sign and launch `/Applications/MacStage.app`. If already installed, save your work and quit MacStage first. To update, run `./scripts/build.sh --release` in the updated checkout with the same signing identity.

```bash
git clone https://github.com/daiyouliang01-bit/stage.git
cd stage
./scripts/build.sh --bootstrap --release
```

**Windows 10 / 11 x64** · Download `stage-windows-x64` from a successful [Windows CI run](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml). Extract the archive and open `Stage.exe`. To build locally, use the Rust MSVC toolchain from the repository root.

```powershell
cargo build --release --manifest-path windows-app/Cargo.toml
.\windows-app\target\release\Stage.exe
```

On Windows, use `Ctrl + Alt + 1` for cards, `Ctrl + Alt + 2 / 3 / 4` for one to three columns, `Ctrl + Alt + M` to switch displays and `Ctrl + Alt + R` to return windows.

## Data, development and licensing

Data lives in `~/Library/Application Support/MacStage/` on Mac and `%LOCALAPPDATA%\Stage\` on Windows. The shelf keeps clipboard history while running. Check the contents and destination before sending to another app. Remove private documents, account details and messages from bug reports.

[Developer guide](AGENTS.md) · [Window restoration](docs/decisions/0006-borrow-and-return-windows.md) · [Property tests](docs/BUG_TO_PROPERTY_LEDGER.md) · [Verification scope](docs/INVARIANTS_AND_PROOFS.md) · [Contributing](CONTRIBUTING.md) · [Contributor agreement](CLA.md)

Free for personal, noncommercial use. Commercial use requires a separate license.

[Noncommercial license](LICENSE) · [Commercial licensing](COMMERCIAL-LICENSE.md)
