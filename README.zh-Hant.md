<div align="center">

<img src="docs/images/stage.png" width="76" alt="" />

# Stage

**固定一個視窗，隨時切換旁邊的內容。**

Stage 把桌面上的 App 排成一到三欄。左邊寫程式，右邊切換 AI 對話、文件和終端機。

[简体中文](README.md) · **繁體中文** · [English](README.en.md) · [日本語](README.ja.md)

[**安裝與更新**](#install)　·　[圖文教學](docs/promo/tour/zh-Hant.md)　·　[建置與測試](docs/agents/commands.md)　·　[回報問題](https://github.com/daiyouliang01-bit/stage/issues)

<sub>macOS 14+　·　Windows 10 / 11 x64</sub>

<img src="docs/images/tour-zh-Hant.webp" alt="並排兩個視窗，移出地圖，再從第二個螢幕拖回" width="800" />

<sub>Mac 操作示範 · 將視窗從底列拖出，再把它接回來</sub>

</div>

## 看看實際介面

寫程式時，按兩下底列的編輯器圖示，將它固定在第一欄。等 AI 修改程式碼時，點瀏覽器查文件。完成後再點回 AI 對話，編輯器仍留在左邊。

![MacStage 實機畫面，展示分欄、淺色與深色外觀和空間模式](docs/images/hero-stage-workflow.gif)

## 用地圖和備忘錄試一次

1. 開啟 MacStage，在「系統設定 → 隱私權與安全性 → 輔助使用」裡允許它調整視窗。需要實景預覽時，再開啟螢幕錄製權限。
2. 開啟地圖和備忘錄。首次使用預設進入舞台，已有使用者沿用上次的模式。若看到卡片牆，按兩下一張卡片回到舞台。
3. 點選底列 **2**，把兩個視窗圖示拖曳到列內最前面。按兩下備忘錄圖示把它固定在首位，再點地圖。此時可以邊查路線邊寫行程。
4. 只想寫作時點 **1**。需要同時看第三份資料時點 **3**。遇到不能縮小的 App，Stage 可能減少顯示的欄數。

**找不到視窗？** 在 MacStage 內按 `⌘ K`，或從其他 App 按 `⌃ ⌥ K`，輸入 App 名稱或視窗標題並選擇。下文的觸控式軌跡板操作和拖出接回適用於 macOS。

## 決定哪些視窗留在舞台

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

## 從一個視窗到整個桌面

- **單欄中轉籃** · 按 `⌃ ⌥ S` 展開右側中轉籃。複製地址後，點圖釘可以暫時保留。歷史和固定項只保留到結束 MacStage，重要內容請另存。
- **觸控式軌跡板** · 在底列兩指捲動未固定的欄位。在舞台模式下，三指左右滑動切換相鄰視窗。如果系統切換了桌面，可改用底列箭頭或下方快速鍵。
- **空間模式** · 點選底列左側格狀按鈕檢視卡片牆，按一下預覽，按兩下進入舞台。使用 AI 工具時，頂端列可顯示已辨識的活動和本機額度，詳見[額度設定](docs/QUOTA_PROVIDERS.md)。

![單欄編輯和右側中轉籃](docs/images/01-stage-1col-focus.jpg)

| Mac 快速鍵 | 用途 |
| --- | --- |
| `⌃ ⌥ 1` | 空間模式 |
| `⌃ ⌥ 2` / `⌃ ⌥ 3` / `⌃ ⌥ 4` | 單欄 / 雙欄 / 三欄 |
| `⌃ ⌥ ←` / `⌃ ⌥ →` / `⌃ ⌥ ↑` | 向左 / 向右捲動底列，或回到最前 |
| `⌃ ⌥ ,` / `⌃ ⌥ D` | 快速設定 / 切換外觀 |

`⌃` 是 Control，`⌥` 是 Option。若全域快速鍵沒有反應，檢查快速設定中的開關和系統按鍵衝突。

<a name="install"></a>

## 安裝與更新

**macOS 14 或更高版本** · 使用 Xcode 16 或更新版本，或配套的命令列工具。下面的命令會建置、簽名並啟動 `/Applications/MacStage.app`。如果已安裝，先儲存工作並正常結束程式。更新時在現有存放庫執行 `./scripts/build.sh --release`，保持簽名身份一致。

```bash
git clone https://github.com/daiyouliang01-bit/stage.git
cd stage
./scripts/build.sh --bootstrap --release
```

**Windows 10 / 11 x64** · 在 [Windows CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml) 成功的執行中下載 `stage-windows-x64`，解壓後執行 `Stage.exe`。也可在存放庫根目錄用 Rust MSVC 工具鏈建置。

```powershell
cargo build --release --manifest-path windows-app/Cargo.toml
.\windows-app\target\release\Stage.exe
```

Windows 上按 `Ctrl + Alt + 1` 檢視卡片，按 `Ctrl + Alt + 2 / 3 / 4` 選擇一至三欄，按 `Ctrl + Alt + M` 切換螢幕，按 `Ctrl + Alt + R` 歸還視窗。

## 資料、開發與許可

macOS 資料目錄為 `~/Library/Application Support/MacStage/`，Windows 為 `%LOCALAPPDATA%\Stage\`。中轉籃在執行時記錄剪貼簿歷史。投遞到其他 App 前，請核對目標視窗和內容。回報問題時請隱去文稿、帳號和訊息。

[開發入口](AGENTS.md) · [視窗恢復機制](docs/decisions/0006-borrow-and-return-windows.md) · [屬性測試](docs/BUG_TO_PROPERTY_LEDGER.md) · [驗證邊界](docs/INVARIANTS_AND_PROOFS.md) · [參與貢獻](CONTRIBUTING.md) · [貢獻者協議](CLA.md)

個人非商業使用免費，商業用途需另行授權。

[非商業許可](LICENSE) · [商業授權](COMMERCIAL-LICENSE.md)
