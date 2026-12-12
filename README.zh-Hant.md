<div align="center">

<img src="docs/images/stage.png" width="76" alt="" />

# Stage（MacStage）

**純原生 macOS & Windows 桌面與 AI Agent 統一工作台**

*把編輯器、終端機、瀏覽器和 AI 對話放上同一個舞台。固定正在寫的程式碼，隨手切換旁邊的視窗。*

[简体中文](README.md) · **繁體中文** · [English](README.en.md) · [日本語](README.ja.md)

[![macOS](https://img.shields.io/badge/macOS-14%2B%20SwiftUI%20%2B%20AppKit-000000?logo=apple&logoColor=white)](macos-app)
[![Windows](https://img.shields.io/badge/Windows-10%2F11%20Rust%20%2B%20Win32%2FDWM-0078D6?logo=windows&logoColor=white)](windows-app)
[![Rust core](https://img.shields.io/badge/Core-Rust%20%2B%20C11%20ABI-DEA584?logo=rust&logoColor=black)](core)
[![macOS CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/ci.yml/badge.svg)](https://github.com/daiyouliang01-bit/stage/actions/workflows/ci.yml)
[![Windows CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml/badge.svg)](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml)
[![Formal Proofs](https://img.shields.io/badge/Z3%20%2F%20BMC-models-16a34a)](docs/INVARIANTS_AND_PROOFS.md)
[![Property Tests](https://img.shields.io/badge/Property%20Tests-Swift%20%2B%20Rust-2563eb)](docs/BUG_TO_PROPERTY_LEDGER.md)
[![License](https://img.shields.io/badge/License-PolyForm--NC--1.0%20%7C%20Commercial-d97706)](LICENSE)

<br />

<img src="docs/images/hero-stage-workflow.gif" alt="MacStage 實機工作流演示" width="92%" />

<sub>▲ <b>macOS 實機演示</b>　Dawn 晨光 · 單欄與中轉籃 → 雙欄對照 → 三欄並排 → Dusk 暗夜 · 空間卡片牆</sub>

[為什麼做 Stage](#why) · [真實介面與動圖演示](#gallery) · [舞台操作](#controls) · [自適應引擎](#engine) · [實測與驗證](#tests)<br />
[安裝與建置](#install) · [跨平台架構](#architecture) · [隱私與權限](#privacy) · [參與貢獻](#contributing) · [授權協議](#license)

</div>

---

<a name="why"></a>

## 為什麼做 Stage？

一邊等 Codex 修改程式碼，一邊查 API 文件。終端機報錯，想把記錄檔拉到編輯器旁邊。剛排好視窗，另一個 Agent 又完成了任務。

這幾次切換裡，真正需要換掉的往往只有畫面右半部。Stage 把桌面分成 **1 / 2 / 3 欄**，用底列選擇每一欄裡的實際的 App 視窗。你可以讓編輯器一直留在左邊，也可以退到空間模式，看看其他任務進行到了哪一步。

| 工作場景 | 反覆出現的問題 | Stage 的做法 |
| :--- | :--- | :--- |
| **程式設計與除錯** | 切到終端機後，報錯對應的原始碼被蓋住 | 按兩下固定編輯器，在另一欄切換終端機、文件和 AI 對話 |
| **多 Agent 並行** | 來回開啟各個工具，確認最新回覆和剩餘額度 | 從頂端列檢視可識別的活動和本機額度，再進入對應視窗檢查結果 |
| **雙螢幕工作** | 同一個瀏覽器裡，文件要留在主螢幕，監控要單獨放到第二個螢幕 | 拖出監控視窗的圖示，文件仍在原來的欄位 |
| **查資料與寫作** | 參考頁、筆記、圖片和複製過的連結散落各處 | 雙欄對照，切回單欄時用右側中轉籃暫存素材 |

---

<a name="gallery"></a>

## 真實介面與動圖演示

> 這一節展示 macOS 客戶端的實機畫面。後面的「京都散步」是操作動畫，Windows 的安裝與快速鍵單獨列在下方。

### 1. 統一舞台 · 單欄聚焦與中轉籃 / 雙欄對照 / 三欄並排

<table>
  <tr>
    <td width="50%" align="center" valign="top">
      <img src="docs/images/01-stage-1col-focus.jpg" alt="單欄聚焦 + 右側中轉籃" /><br />
      <strong>單欄聚焦 + 右側中轉籃</strong><br />
      <sub>主視窗留給創作，右側暫存複製的文字、圖片和檔案。</sub>
    </td>
    <td width="50%" align="center" valign="top">
      <img src="docs/images/02-stage-multi-col.jpg" alt="三欄並排 + 固定尺寸視窗居中" /><br />
      <strong>三欄並排 + 固定尺寸視窗居中</strong><br />
      <sub>文字編輯、指令碼編輯器和計算機並排。計算機按自身尺寸居中。</sub>
    </td>
  </tr>
</table>

- **原生視窗** · 在左欄用輸入法寫程式碼，右欄直接操作瀏覽器，App 自己的選單和快速鍵仍然可用。
- **配置細節** · macOS 的上下欄各高 `44pt`，欄間預留 `6pt`，右側抽屜與主欄相隔 `4pt`。可用寬度不夠時，Stage 會根據視窗的最小尺寸調整欄數。

### 2. 新開 App 自動接管 · 從啟動視窗到主視窗

<div align="center">
  <img src="docs/images/demo-auto-adopt.gif" alt="從外部開啟計算機，Stage 將它放進單欄並居中，右側中轉籃保持展開。" width="84%" />
  <br />
  <sub>▲ 從外部開啟計算機，Stage 將它放進單欄並居中，右側中轉籃保持展開。</sub>
</div>

**從 Dock / Spotlight 開啟新 App。** 舞台處於活動狀態時，Stage 會識別目前螢幕上符合條件的主視窗。系統浮層、工具面板、原生全螢幕視窗和臨時對話方塊有各自的處理規則。

**先登入，再進入主介面。** 登入小窗消失後，App 可能新建一個更大的主視窗。Stage 重新核對視窗身分和實際尺寸，避免把登入框的寬高繼續套給主介面。

### 3. 統一 `44pt` 頂端列 · AI Agent 動態、額度與 Dawn / Dusk 雙主題

<div align="center">
  <img src="docs/images/03-dual-theme-and-topbar.jpg" alt="上方展示頂端列組合與底列切換器，下方對比 Dawn 晨光和 Dusk 暗夜。" width="92%" />
  <br />
  <sub>▲ 上方展示頂端列組合與底列切換器，下方對比 Dawn 晨光和 Dusk 暗夜。</sub>
</div>

- **頂端列左側** · 關注正在執行的應用。活動訊息提供線索，點選進入對應視窗檢視完整上下文。需要確認任務是否成功時，以原應用的輸出為準。
- **訂閱額度** · 支援讀取 Claude、Antigravity、Codex 等工具可用的本機資料。顯示內容取決於各工具提供的欄位和更新時間。
- **頂端列右側** · 從訪達、下載、中轉籃進入常用操作，或開啟顯示器選單、切換主題、撥出 `⌘ K` 命令面板。

<details>
<summary><b>擴充額度顯示 · 用 quotas.d 串接自己的工具</b></summary>

在 Mac 頂端列的額度面板開啟 `quotas.d`。讓本機腳本把狀態寫到該目錄的 JSON 檔案，例如 `~/.stage/quotas.d/workbuddy.json`。下面是演示資料，表示 5 小時週期內還剩 82%，輸出速度為每秒 58 個 token。

```json
{
  "provider": "workbuddy",
  "name": "WorkBuddy",
  "windows": [{ "label": "5h", "remainingPercent": 82 }],
  "tokensPerSecond": 58
}
```

只寫需要顯示的狀態欄位，避免放入帳號憑證。完整欄位和多帳號示例見 [額度串接指南](docs/QUOTA_PROVIDERS.md)。

</details>

### 4. 空間模式 · 從全域性卡片牆回到手邊的工作

<div align="center">
  <img src="docs/images/04-spatial-wall.jpg" alt="Dusk 暗夜 · 空間卡片牆。按一下檢視預覽，按兩下回到舞台。" width="92%" />
  <br />
  <sub>▲ Dusk 暗夜 · 空間卡片牆。按一下檢視預覽，按兩下回到舞台。</sub>
</div>

底列左側的 **`⊞  1  2  3`** 在空間模式和三種欄數之間切換。例如你開了幾份同名文件，先在卡片牆裡看內容，找到要繼續編輯的那一份，再按兩下回到舞台。

---

<a name="controls"></a>

## macOS 舞台操作 · 把一個視窗送出去，再接回來

### 京都散步 · 75 秒操作指南

<div align="center">
  <img src="docs/images/tour-zh-Hant.webp" alt="操作動畫節選 · 地圖與備忘錄並排 → 拖出底列 → 跨螢幕接回" width="800" />
  <br />
  <sub>▲ 操作動畫節選 · 地圖與備忘錄並排 → 拖出底列 → 跨螢幕接回</sub>
</div>

**[檢視全部 12 個章節與旁白](docs/promo/tour/zh-Hant.md)** · [字幕檔案 (.srt)](docs/promo/tour/Stage-zh-Hant.srt)

### 用地圖和備忘錄試一次

1. 開啟 MacStage，在「系統設定 → 隱私權與安全性 → 輔助使用」裡允許它調整視窗。需要實景預覽時，再開啟螢幕錄製權限。
2. 開啟地圖和備忘錄。首次使用預設進入舞台，已有使用者沿用上次的模式。若看到卡片牆，按兩下一張卡片回到舞台。
3. 點選底列 **2**，把兩個視窗圖示拖曳到列內最前面。按兩下備忘錄圖示把它固定在首位，再點地圖。此時可以邊查路線邊寫行程。
4. 只想寫作時點 **1**。需要同時看第三份資料時點 **3**。遇到不能縮小的 App，Stage 可能減少顯示的欄數。

**找不到視窗？** 在 MacStage 內按 `⌘ K`，或從其他 App 按 `⌃ ⌥ K`，輸入 App 名稱或視窗標題並選擇。下文的觸控式軌跡板操作和拖出接回適用於 macOS。

### 決定哪些視窗留在舞台

符合條件的一般視窗預設出現在底列，只有目前可見的欄位參與排版。你可以單獨釋放一份文稿，同一個 App 裡的其他文稿仍由 Stage 管理。

| 想做什麼 | 操作 |
| --- | --- |
| 切換或固定 | 按一下圖示切換，按兩下固定到首位，再按兩下取消。按住圖示在列內拖曳可排序。 |
| 暫時移出 | 按住底列圖示，向上或向其他方向拖出圖示區再放開。圖示保留並帶箭頭。只有一個螢幕時，視窗退到舞台後方，有多個螢幕時，優先移至放開滑鼠時所在的另一個螢幕。 |
| 繼續獨立使用 | 在 **macOS Dock**中開啟已釋放的視窗。Stage 不會因這次啟用把它排回來。 |
| 重新接管 | 點 **Stage 底列**上帶箭頭的圖示。有多個螢幕時，也可按住標題列，等整個視窗進入舞台所在螢幕後再放開。視窗太大時直接點圖示。 |
| 移動整個舞台 | 拖曳頂端列左側線上人數或捲動訊息區，到目標螢幕後放開。也可以用頂端列的顯示器選單。 |
| 暫時收起或關閉 | 黃色按鈕最小化，重新選擇可恢復。紅色按鈕關閉文稿，有其他可用視窗時會補位。要暫時獨立使用，請拖出圖示。 |

手動釋放只在這次使用期間有效。想結束排版時，在指令面板中選擇「归还全部外部窗口」。Stage 會嘗試把仍在管理的視窗放回原位。

> [!TIP]
> **同一個 App，兩個視窗。** 把監控面板拖到第二個螢幕，API 文件仍留在編輯器旁邊。從 macOS Dock 喚起監控只會把它帶到眼前。點 Stage 底列上帶箭頭的圖示，才會把它放回配置。

### 觸控式軌跡板與全域性快速鍵

- **單欄中轉籃** · 按 `⌃ ⌥ S` 展開右側中轉籃。複製地址後，點圖釘可以暫時保留。歷史和固定項只保留到結束 MacStage，重要內容請另存。
- **觸控式軌跡板** · 在底列兩指捲動未固定的欄位。在舞台模式下，三指左右滑動切換相鄰視窗。如果系統切換了桌面，可改用底列箭頭或下方快速鍵。
- **空間模式** · 點選底列左側格狀按鈕檢視卡片牆，按一下預覽，按兩下進入舞台。使用 AI 工具時，頂端列可顯示已辨識的活動和本機額度，詳見[額度設定](docs/QUOTA_PROVIDERS.md)。

| Mac 快速鍵 | 用途 |
| --- | --- |
| `⌃ ⌥ 1` | 空間模式 |
| `⌃ ⌥ 2` / `⌃ ⌥ 3` / `⌃ ⌥ 4` | 單欄 / 雙欄 / 三欄 |
| `⌃ ⌥ ←` / `⌃ ⌥ →` / `⌃ ⌥ ↑` | 向左 / 向右捲動底列，或回到最前 |
| `⌃ ⌥ ,` / `⌃ ⌥ D` | 快速設定 / 切換外觀 |

`⌃` 是 Control，`⌥` 是 Option。若全域快速鍵沒有反應，檢查快速設定中的開關和系統按鍵衝突。

---

<a name="engine"></a>

## 陌生 App 自適應引擎 · 識別、排布與歸還

把計算機放進三欄配置，它不會變成螢幕寬度的三分之一。終端機往往只能按字元網格改變大小。有些 App甚至在啟動後才決定主視窗尺寸。下面這幾條路徑決定了 Stage 如何處理這些差異。

| 場景 | 主要實作 | 實際行為 |
| :--- | :--- | :--- |
| **首次開啟或登入換窗** | `AdoptionDecision` · `detectTiledWindowReplacement` | 區分主視窗、工具面板和彈窗，登入視窗替換後重新判斷 |
| **最小寬度與固定尺寸** | `WindowCapabilities` · `window_capabilities_v3` | 依 App 和螢幕縮放儲存尺寸資訊。配置異常時，可右鍵底列圖示選擇「重置自适应尺寸」 |
| **同名文件與多程序** | `TilingWavePlanner` · `AXWindowGateway` | 按程序分組，同一程序依次排程。操作前核對視窗身分，避免僅憑標題選錯文件 |
| **外接螢幕斷開** | `StageLayout` · 顯示器可見區域 | 恢復時把目標外框限制在目前可用螢幕內 |
| **應用拒絕縮放** | `WindowRecoveryJournal` | 寫入後回讀位置和尺寸。未確認恢復時保留記錄供重試 |

> **為什麼要記錄第一次的位置？** 從雙欄切到三欄，再回到單欄，文件可能已移動三次。Stage 在第一次搬動前儲存原位，後續排布沿用這份記錄。選擇「归还此窗口」時，目標是它最初所在的位置。詳見 [ADR 0006](docs/decisions/0006-borrow-and-return-windows.md)。

---

<a name="tests"></a>

## 實測效能與形式化驗證

**一次修復，留下一條可重現的反例。** 例如，滑鼠按下後底列剛好重排，鬆手時游標下已經是另一份文件。測試要檢查被釋放的是哪扇視窗，還要驗證另一份文件的位置和接管狀態。

| 驗證路徑 | 入口 | 覆蓋範圍 |
| :--- | :--- | :--- |
| Swift | `./scripts/test.sh` | 邏輯、系統互動、屬性測試和歷史斷言 |
| macOS 原生雙視窗 | `./scripts/test.sh --native-windows` | 同名文件、拒絕縮放、部分歸還與重試，需輔助使用權限 |
| Z3 / 有限模型 | [證明清單](docs/INVARIANTS_AND_PROOFS.md) | 核對約束、重現舊規則的反例，在給定邊界內檢查修復 |
| Rust / Win32 | [Windows CI](.github/workflows/windows.yml) | Rust 核心與模擬測試，以及 Windows 環境中的原生桌面檢查 |

> [!NOTE]
> **歷史實測 · macOS 27**　舊版記錄的熱切換為 `21–74 ms`，多欄切換中位數為 `187 ms`。這些資料來自此前的測試環境。本次修改只涉及說明，未重新測量響應時間。

[故障與屬性測試臺賬](docs/BUG_TO_PROPERTY_LEDGER.md) · [驗證命令與執行條件](docs/agents/commands.md)

---

<a name="install"></a>

## 快速安裝與建置

### macOS · SwiftUI + AppKit

**macOS 14 或更高版本** · 使用 Xcode 16 或更新版本，或配套的命令列工具。下面的命令會建置、簽名並啟動 `/Applications/MacStage.app`。如果已安裝，先儲存工作並正常結束程式。更新時在現有存放庫執行 `./scripts/build.sh --release`，保持簽名身分一致。

```bash
git clone https://github.com/daiyouliang01-bit/stage.git
cd stage
./scripts/build.sh --bootstrap --release
```

> [!TIP]
> **原地更新與簽名。** 已安裝的應用請保留原有 `.app` 包。可透過 `MACSTAGE_SIGN_ID` 指定本機簽名身分，更換身分可能需要重新授權。詳見 [ADR 0001](docs/decisions/0001-in-place-codesign.md)。

### Windows · Rust + Win32 / DWM

**Windows 10 / 11 x64** · 在 [Windows CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml) 成功的執行中下載 `stage-windows-x64`，解壓後執行 `Stage.exe`。也可在存放庫根目錄用 Rust MSVC 工具鏈建置。

```powershell
cargo build --release --manifest-path windows-app/Cargo.toml
.\windows-app\target\release\Stage.exe
```

Windows 上按 `Ctrl + Alt + 1` 檢視卡片，按 `Ctrl + Alt + 2 / 3 / 4` 選擇一至三欄，按 `Ctrl + Alt + M` 切換螢幕，按 `Ctrl + Alt + R` 歸還視窗。

<details>
<summary><b>開發者選項 · 測試、交叉編譯與 Windows 命令列</b></summary>

在 macOS 上建置獨立除錯版本並執行 Swift 測試。

```bash
swift build
PBT_SEED=238 ./scripts/test.sh --pure-only
```

在存放庫根目錄執行 Rust 測試。使用 macOS 交叉編譯時，需先準備 Rust Windows GNU 目標和 MinGW-w64，再執行最後一行。

```bash
cargo test --release --manifest-path core/Cargo.toml
cargo test --release --manifest-path windows-app/Cargo.toml
./scripts/build-windows.sh --release
```

`Stage.exe --self-test` 執行自檢，`--bench` 執行基準測試。`--restore-windows` 會嘗試移動視窗，`--reset-capabilities` 會清除已學習的尺寸記錄。

</details>

---

<a name="architecture"></a>

## 跨平台架構 · macOS / Rust Core / Windows

Mac 版用 SwiftUI 和 AppKit 繪製介面，透過 Accessibility 操作真實視窗。Windows 版透過 Win32 和 DWM 操作視窗，並直接依賴 `core/`。Mac 版在 Swift 中獨立實現配置與歸還邏輯，兩端需要分別驗證。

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

**從一次點選開始讀原始碼。** 在卡片牆按兩下一份文件，沿著下面的路徑看它如何進入舞台。想核對它離開時如何歸還，接著讀恢復記錄檔。

- **macOS**　[StageViews](macos-app/Sources/StageViews.swift) → [MissionStore](macos-app/Sources/MissionStore+Stage.swift) → [PerimeterStageController](macos-app/Sources/PerimeterStageController.swift) → [WindowTilingEngine](macos-app/Sources/WindowTilingEngine.swift) → [WindowRecoveryJournal](macos-app/Sources/WindowRecoveryJournal.swift)
- **Windows**　[StageApp](windows-app/src/app.rs) → [StageTiler](windows-app/src/engine/tiler.rs) → [StageJournal](windows-app/src/engine/journal.rs) · [Rust Core](core/src/lib.rs)

[接手指南](AGENTS.md) · [術語表](docs/GLOSSARY.md) · [設計決策](docs/decisions/README.md) · [跨平台路線圖](docs/MULTIPLATFORM_ROADMAP.md)

---

<a name="privacy"></a>

## 隱私、權限與本機資料

- **輔助使用** · Mac 版依靠它讀取視窗位置、調整尺寸和歸還視窗。開啟後仍無法排列時，先檢查系統設定裡授權的是目前安裝的 MacStage。
- **螢幕錄製** · 實景預覽等功能需要額外權限。只使用基礎視窗排布時，可以先跳過。參見 [視窗採集決策](docs/decisions/0002-no-display-capture.md)。
- **視窗恢復** · Mac 上的 `Recovery/viewport-journal.json` 儲存視窗的原始位置與身分資訊。恢復遇到問題時，先保留記錄檔，避免丟失尚未歸還的記錄。

macOS 資料目錄為 `~/Library/Application Support/MacStage/`，Windows 為 `%LOCALAPPDATA%\Stage\`。中轉籃在執行時記錄剪貼簿歷史。投遞到其他 App 前，請核對目標視窗和內容。回報問題時請隱去文稿、帳號和訊息。

---

<a name="contributing"></a>

## 參與貢獻 / Contributing

如果某個 App總是擠出欄位，歡迎提交 [GitHub Issue](https://github.com/daiyouliang01-bit/stage/issues)。請附上App 與系統版本、螢幕排列、目前欄數、重現步驟，以及預期和實際的視窗位置。一個能穩定重現問題的最小例子，通常比全螢幕錄影更有幫助。

[參與貢獻](CONTRIBUTING.md) · [貢獻者協議](CLA.md)

---

<a name="license"></a>

## 原始碼與授權協議 · 個人非商業免費 / 商用另行授權

個人非商業使用免費，商業用途需另行授權。原始碼按照 **PolyForm Noncommercial License 1.0.0** 提供。企業內部部署和商業產品整合請參閱商業授權說明。

[非商業許可](LICENSE) · [商業授權](COMMERCIAL-LICENSE.md)
