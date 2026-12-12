<div align="center">

<img src="docs/images/stage.png" width="76" alt="" />

# Stage（MacStage）

**デスクトップアプリと AI エージェントを一つにまとめる macOS・Windows ネイティブのワークスペース**

*エディタ、ターミナル、ブラウザ、AI との対話を一つのステージに。コードを表示したまま、隣のウインドウだけを切り替えられます。*

[简体中文](README.md) · [繁體中文](README.zh-Hant.md) · [English](README.en.md) · **日本語**

[![macOS](https://img.shields.io/badge/macOS-14%2B%20SwiftUI%20%2B%20AppKit-000000?logo=apple&logoColor=white)](macos-app)
[![Windows](https://img.shields.io/badge/Windows-10%2F11%20Rust%20%2B%20Win32%2FDWM-0078D6?logo=windows&logoColor=white)](windows-app)
[![Rust core](https://img.shields.io/badge/Core-Rust%20%2B%20C11%20ABI-DEA584?logo=rust&logoColor=black)](core)
[![macOS CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/ci.yml/badge.svg)](https://github.com/daiyouliang01-bit/stage/actions/workflows/ci.yml)
[![Windows CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml/badge.svg)](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml)
[![Formal Proofs](https://img.shields.io/badge/Z3%20%2F%20BMC-models-16a34a)](docs/INVARIANTS_AND_PROOFS.md)
[![Property Tests](https://img.shields.io/badge/Property%20Tests-Swift%20%2B%20Rust-2563eb)](docs/BUG_TO_PROPERTY_LEDGER.md)
[![License](https://img.shields.io/badge/License-PolyForm--NC--1.0%20%7C%20Commercial-d97706)](LICENSE)

<br />

<img src="docs/images/hero-stage-workflow.gif" alt="MacStage の実際の操作画面" width="92%" />

<sub>▲ <b>macOS 実機デモ</b>　Dawn · 1 列とシェルフ → 2 列で比較 → 3 列表示 → Dusk · 空間モードのカード一覧</sub>

[開発の背景](#why) · [実際の画面](#gallery) · [操作ガイド](#controls) · [自動調整](#engine) · [検証](#tests)<br />
[インストール](#install) · [アーキテクチャ](#architecture) · [プライバシー](#privacy) · [開発に参加](#contributing) · [ライセンス](#license)

</div>

---

<a name="why"></a>

## なぜ Stage を作ったのか

Codex がコードを修正している間に API の資料を読む。テストが失敗したら、エディタの隣でターミナルの出力を確認する。そこへ別のエージェントから完了の知らせが届く。

この間、入れ替えたいのは右側だけです。Stage では実際のアプリのウインドウを **1・2・3 列**に並べます。左側にエディタを固定し、隣のウインドウを下のバーから選びます。空間モードに切り替えれば、ほかの作業も見渡せます。

| 作業 | 困ること | Stage での操作 |
| :--- | :--- | :--- |
| **デバッグ** | エラーの出た行がターミナルに隠れる | エディタを固定し、隣でログ、資料、AI チャットを切り替える |
| **複数の AI** | 進捗と残りの使用枠をツールごとに確認する | 上部のバーで取得できた情報を確認し、対象のウインドウを開く |
| **複数の画面** | 同じブラウザの資料と監視画面を別々に置きたい | 監視画面のアイコンだけをドラッグして外す |
| **調査と執筆** | メモや画像、リンクが散らばる | 2 列で見比べ、1 列で書くときはシェルフにコピーした資料を残す |

---

<a name="gallery"></a>

## 実際の画面と操作デモ

> このセクションは Mac 版の実際の画面です。後半の「京都さんぽ」は操作アニメーションです。Windows 版の導入手順とショートカットは下にまとめています。

### 1. ステージ · 1 列で集中、2 列で比較、3 列で並行作業

<table>
  <tr>
    <td width="50%" align="center" valign="top">
      <img src="docs/images/01-stage-1col-focus.jpg" alt="1 列表示と右側のシェルフ" /><br />
      <strong>1 列表示と右側のシェルフ</strong><br />
      <sub>作業中のウインドウの横に、コピーしたテキスト、画像、ファイルを置けます。</sub>
    </td>
    <td width="50%" align="center" valign="top">
      <img src="docs/images/02-stage-multi-col.jpg" alt="3 列表示と固定サイズのウインドウ" /><br />
      <strong>3 列表示と固定サイズのウインドウ</strong><br />
      <sub>テキストエディット、スクリプトエディタ、計算機を並べ、計算機は元のサイズで中央に配置します。</sub>
    </td>
  </tr>
</table>

- **ネイティブウインドウ** · 左で入力しながら右のブラウザを直接操作できます。各アプリのメニューとショートカットも使えます。
- **レイアウト** · Mac 版は上下のバーが各 `44pt`、列の間隔が `6pt`、右のシェルフとの間隔が `4pt` です。最小サイズに応じて表示する列数を調整します。

### 2. アプリの自動取り込み · 起動画面からメインウインドウへ

<div align="center">
  <img src="docs/images/demo-auto-adopt.gif" alt="外部から計算機を開くと、シェルフを開いたまま列の中央に配置されます。" width="84%" />
  <br />
  <sub>▲ 外部から計算機を開くと、シェルフを開いたまま列の中央に配置されます。</sub>
</div>

**Dock や Spotlight から起動。** ステージが有効なとき、同じ画面に開いた対象のメインウインドウを認識します。システムの表示、ツールパネル、フルスクリーン、一時的なダイアログは個別に扱います。

**ログイン後の切り替え。** 小さなログイン画面が閉じ、別の大きなウインドウが作られるアプリもあります。Stage はウインドウの識別情報と実際のサイズを調べ直し、古い寸法が合わなければ更新します。

### 3. 高さ `44pt` の上部バー · AI の動き、使用枠、Dawn / Dusk

<div align="center">
  <img src="docs/images/03-dual-theme-and-topbar.jpg" alt="上段はバーの表示パターンと切り替え操作、下段は Dawn と Dusk の比較です。" width="92%" />
  <br />
  <sub>▲ 上段はバーの表示パターンと切り替え操作、下段は Dawn と Dusk の比較です。</sub>
</div>

- **アクティビティ** · 更新をクリックすると対象のウインドウに移動します。タスクの成否は元のアプリの出力で確認してください。
- **使用枠** · Claude、Antigravity、Codex などのローカルデータを表示できます。項目や更新時刻は各ツールによって異なります。
- **右側の操作** · Finder、ダウンロード、シェルフのほか、画面の選択、テーマの変更、`⌘ K` のコマンドパレットを利用できます。

<details>
<summary><b>quotas.d で独自ツールの使用枠を表示する</b></summary>

Mac の使用枠パネルから `quotas.d` を開き、ローカルスクリプトで `~/.stage/quotas.d/workbuddy.json` などに状態を書き込みます。次の例は 5 時間枠の残りが 82%、出力速度が毎秒 58 トークンの状態です。

```json
{
  "provider": "workbuddy",
  "name": "WorkBuddy",
  "windows": [{ "label": "5h", "remainingPercent": 82 }],
  "tokensPerSecond": 58
}
```

表示する情報だけを書き込み、認証情報は含めないでください。項目の詳細と複数アカウントの例は[使用枠の設定](docs/QUOTA_PROVIDERS.md)をご覧ください。

</details>

### 4. 空間モード · カード一覧から作業に戻る

<div align="center">
  <img src="docs/images/04-spatial-wall.jpg" alt="Dusk · カードをクリックしてプレビュー、ダブルクリックでステージに戻ります。" width="92%" />
  <br />
  <sub>▲ Dusk · カードをクリックしてプレビュー、ダブルクリックでステージに戻ります。</sub>
</div>

左下の **`⊞  1  2  3`** で一覧と 3 種類の列表示を切り替えます。同じ名前の書類が複数あるときは、カードの内容を見比べてから、目的の書類に戻れます。

---

<a name="controls"></a>

## Mac の操作 · ウインドウを外して、また戻す

### 京都さんぽ · 75 秒の操作ガイド

<div align="center">
  <img src="docs/images/tour-ja.webp" alt="操作アニメーションの抜粋 · マップとメモを並べる → バーから外す → 別の画面から戻す" width="800" />
  <br />
  <sub>▲ 操作アニメーションの抜粋 · マップとメモを並べる → バーから外す → 別の画面から戻す</sub>
</div>

**[全 12 章とナレーション](docs/promo/tour/ja.md)** · [字幕 (.srt)](docs/promo/tour/Stage-ja.srt)

### マップとメモで試す

1. MacStage を起動し、「システム設定 → プライバシーとセキュリティ → アクセシビリティ」で MacStage にウインドウの操作を許可します。ライブプレビューを使う場合は画面収録も許可します。
2. マップとメモを開きます。初回はステージモード、次回からは前回のモードで起動します。カードの一覧が表示されたら、カードをダブルクリックしてステージに戻ります。
3. 下のバーで **2** をクリックし、メモとマップのアイコンを先頭にドラッグします。メモをダブルクリックして先頭に固定し、マップをクリックします。これで、経路を調べながら旅程を書けます。
4. 執筆に集中するには **1**、資料をもう一つ並べるには **3** をクリックします。アプリが必要とする最小幅によっては、表示する列が減る場合があります。

**ウインドウが見つからないとき** は、MacStage が最前面なら `⌘ K`、他のアプリからは `⌃ ⌥ K` を押し、アプリ名かウインドウのタイトルで検索して選びます。以下のジェスチャとドラッグ操作は macOS 向けです。

### ステージに残すウインドウを選ぶ

操作できる通常のウインドウは自動で下のバーに表示されます。配置が変わるのは表示中の列だけです。同じアプリの書類を複数開いていても、一つずつステージから外せます。

| 目的 | 操作 |
| --- | --- |
| 切り替えと固定 | アイコンをクリックして切り替えます。ダブルクリックで先頭に固定し、もう一度ダブルクリックすると解除できます。バーの中でドラッグすると順序が変わります。 |
| ステージから外す | アイコンを上など好きな方向にドラッグし、アイコンの領域から出てから離します。アイコンに矢印が付きます。画面が一つならステージの背面へ、複数なら別の画面へ移ります。別の画面で離すと、その画面が優先されます。 |
| 外したまま使う | **macOS の Dock** から開くと、配置に戻さずに手前に表示できます。 |
| ステージに戻す | **Stage の下のバー** で矢印付きのアイコンをクリックします。別の画面からは、タイトルバーをドラッグしてウインドウ全体がステージのある画面に入ってから離します。入りきらない場合はアイコンをクリックします。 |
| ステージを移動 | 上のバーの左側にあるオンライン人数か流れるメッセージを目的の画面までドラッグします。上のバーのディスプレイメニューも使えます。 |
| 最小化と終了 | 黄色のボタンで最小化し、選び直すと元に戻ります。赤いボタンで書類を閉じると、次のウインドウがあれば空いた列に入ります。 |

手動で外した状態は今回のセッション中だけ有効です。配置を終了するにはコマンドパレットで「归还全部外部窗口」を選びます。管理中のウインドウを可能な範囲で元の位置に戻します。

> [!TIP]
> **同じアプリの二つのウインドウ。** 監視画面だけを別の画面に移し、API 資料はエディタの隣に残せます。Dock で監視画面を手前に出し、Stage の矢印付きアイコンで配置に戻します。

### トラックパッドとグローバルショートカット

- **シェルフ** · 1 列で `⌃ ⌥ S` を押すと右側に表示されます。住所をコピーしてピン留めすると、後で取り出せます。履歴とピンはアプリの終了時に消えるので、大切な情報は別に保存してください。
- **トラックパッド** · 下のバーを 2 本指でスクロールすると、固定していない項目が移動します。ステージモードで 3 本指で横にスワイプすると、隣のウインドウに切り替わります。macOS がデスクトップを切り替える場合は、バーの矢印か下記のキーを使います。
- **空間モード** · 左下のグリッドでカードを一覧表示します。クリックでプレビュー、ダブルクリックでステージに戻ります。上のバーでは対応する AI ツールの動作や使用枠も確認できます。[使用枠の設定](docs/QUOTA_PROVIDERS.md)

| Mac のショートカット | 操作 |
| --- | --- |
| `⌃ ⌥ 1` | 空間モード |
| `⌃ ⌥ 2` / `⌃ ⌥ 3` / `⌃ ⌥ 4` | 1 列 / 2 列 / 3 列 |
| `⌃ ⌥ ←` / `⌃ ⌥ →` / `⌃ ⌥ ↑` | バーを左 / 右にスクロール / 先頭に戻す |
| `⌃ ⌥ ,` / `⌃ ⌥ D` | クイック設定 / 外観の切り替え |

`⌃` は Control、`⌥` は Option です。反応しない場合はクイック設定と macOS のショートカットの重複を確認してください。

---

<a name="engine"></a>

## アプリごとの自動調整 · 識別、配置、復元

計算機は固定幅のまま、ターミナルは文字単位でサイズを変えることがあります。起動後にメインウインドウを作り直すアプリもあります。Mac 版は次の手順で違いを扱います。

| 状況 | 主な実装 | 動作 |
| :--- | :--- | :--- |
| **起動とログイン** | `AdoptionDecision` · `detectTiledWindowReplacement` | メインウインドウ、パネル、ポップアップを区別し、ログイン後に再判定 |
| **最小幅と固定サイズ** | `WindowCapabilities` · `window_capabilities_v3` | アプリと表示倍率別に記録。アイコンを右クリックし「重置自适应尺寸」でリセット |
| **同名の書類** | `TilingWavePlanner` · `AXWindowGateway` | プロセス単位でまとめ、同一プロセス内の順番を保ち、操作前に対象を再確認 |
| **画面を取り外した場合** | `StageLayout` · 表示可能な範囲 | 利用可能な画面に収まるよう復元先を調整 |
| **サイズ変更の拒否** | `WindowRecoveryJournal` | 書き込み後に位置とサイズを確認し、未確認の記録は再試行に残す |

> **最初の位置を記録する理由。** 2 列、3 列、1 列と切り替えると、書類は何度も移動します。最初の移動前に位置を保存し、「归还此窗口」でその位置に戻せるようにします。[ADR 0006](docs/decisions/0006-borrow-and-return-windows.md) に詳細があります。

---

<a name="tests"></a>

## 性能測定と形式検証

**修正のきっかけとなった反例を残します。** 例えば、マウスを押してから離すまでにバーが並び替わると、ポインタの位置には別の書類が来ます。どのウインドウが外れ、もう一方がどうなったかを検証します。

| 検証方法 | 実行方法 | 対象 |
| :--- | :--- | :--- |
| Swift | `./scripts/test.sh` | ロジック、システムとの連携、プロパティ、過去の回帰例 |
| Mac の実ウインドウ | `./scripts/test.sh --native-windows` | 同名の書類、サイズ変更の拒否、一部の復元と再試行。アクセシビリティの許可が必要 |
| Z3 / 有界モデル | [証明一覧](docs/INVARIANTS_AND_PROOFS.md) | 旧ルールの反例を再現し、モデルの範囲内で修正を確認 |
| Rust / Win32 | [Windows CI](.github/workflows/windows.yml) | コアと模擬テスト、Windows でのネイティブ動作確認 |

> [!NOTE]
> **過去の実測値 · macOS 27**　以前の測定では、起動済みウインドウの切り替えが `21–74 ms`、複数列への切り替えの中央値が `187 ms` でした。今回のドキュメント更新では再測定していません。

[不具合とプロパティテストの対応表](docs/BUG_TO_PROPERTY_LEDGER.md) · [検証コマンドと実行条件](docs/agents/commands.md)

---

<a name="install"></a>

## インストールとビルド

### macOS · SwiftUI + AppKit

**macOS 14 以降** · Xcode 16 以降または対応するコマンドラインツールが必要です。以下の手順でビルドと署名を行い、`/Applications/MacStage.app` を起動します。インストール済みの場合は作業を保存し、先に MacStage を終了します。更新時は最新のソースで同じ署名 ID を使い、`./scripts/build.sh --release` を実行します。

```bash
git clone https://github.com/daiyouliang01-bit/stage.git
cd stage
./scripts/build.sh --bootstrap --release
```

> [!TIP]
> **上書き更新と署名。** 既存の `.app` を残し、`MACSTAGE_SIGN_ID` で署名 ID を指定できます。署名を変更すると再度許可が必要な場合があります。[ADR 0001](docs/decisions/0001-in-place-codesign.md) を参照してください。

### Windows · Rust + Win32 / DWM

**Windows 10 / 11 x64** · 成功した [Windows CI](https://github.com/daiyouliang01-bit/stage/actions/workflows/windows.yml) から `stage-windows-x64` をダウンロードし、展開して `Stage.exe` を起動します。ローカルでビルドするにはリポジトリのルートで Rust MSVC ツールチェーンを使います。

```powershell
cargo build --release --manifest-path windows-app/Cargo.toml
.\windows-app\target\release\Stage.exe
```

Windows では `Ctrl + Alt + 1` で一覧、`Ctrl + Alt + 2 / 3 / 4` で 1〜3 列、`Ctrl + Alt + M` で画面切り替え、`Ctrl + Alt + R` で元の配置に戻します。

<details>
<summary><b>開発者向け · テスト、クロスコンパイル、Windows CLI</b></summary>

macOS でデバッグ版のビルドと Swift テストを実行します。

```bash
swift build
PBT_SEED=238 ./scripts/test.sh --pure-only
```

リポジトリのルートで Rust テストを実行します。最後の行は、Rust の Windows GNU ターゲットと MinGW-w64 がある macOS でのクロスコンパイル用です。

```bash
cargo test --release --manifest-path core/Cargo.toml
cargo test --release --manifest-path windows-app/Cargo.toml
./scripts/build-windows.sh --release
```

`Stage.exe --self-test` で自己診断、`--bench` でベンチマークを実行します。`--restore-windows` はウインドウを移動し、`--reset-capabilities` は学習済みのサイズ情報を消去します。

</details>

---

<a name="architecture"></a>

## macOS・Rust Core・Windows の構成

Mac 版は SwiftUI と AppKit で画面を描画し、アクセシビリティ機能でウインドウを操作します。Windows 版は Win32 と DWM を使い、`core/` に依存します。Mac 版の配置と復元は Swift で独立して実装しているので、両方の環境で検証が必要です。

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

**一回のクリックを追う。** 書類のカードをダブルクリックしてから配置されるまでを追い、復元時の処理は記録ファイルの実装で確認できます。

- **macOS**　[StageViews](macos-app/Sources/StageViews.swift) → [MissionStore](macos-app/Sources/MissionStore+Stage.swift) → [PerimeterStageController](macos-app/Sources/PerimeterStageController.swift) → [WindowTilingEngine](macos-app/Sources/WindowTilingEngine.swift) → [WindowRecoveryJournal](macos-app/Sources/WindowRecoveryJournal.swift)
- **Windows**　[StageApp](windows-app/src/app.rs) → [StageTiler](windows-app/src/engine/tiler.rs) → [StageJournal](windows-app/src/engine/journal.rs) · [Rust Core](core/src/lib.rs)

[開発ガイド](AGENTS.md) · [用語集](docs/GLOSSARY.md) · [設計判断](docs/decisions/README.md) · [ロードマップ](docs/MULTIPLATFORM_ROADMAP.md)

---

<a name="privacy"></a>

## プライバシー、権限、ローカルデータ

- **アクセシビリティ** · Mac 版でウインドウの位置を読み取り、サイズ変更や復元を行うために使います。動かない場合はインストール中の MacStage に許可があるか確認してください。
- **画面収録** · ライブプレビューなどで必要です。基本的な配置だけなら後回しにできます。[画面の取得方針](docs/decisions/0002-no-display-capture.md) も参照してください。
- **復元記録** · Mac の `Recovery/viewport-journal.json` は元の位置と識別情報を保存します。復元に失敗したときは再試行のために残してください。

保存先は macOS では `~/Library/Application Support/MacStage/`、Windows では `%LOCALAPPDATA%\Stage\` です。シェルフは起動中にクリップボードの履歴を記録します。他のアプリに送る前に内容と送信先を確認してください。不具合を報告する際は、書類、アカウント情報、メッセージを隠してください。

---

<a name="contributing"></a>

## 開発に参加する

特定のアプリが列からはみ出す場合は [GitHub Issue](https://github.com/daiyouliang01-bit/stage/issues) でお知らせください。アプリと OS のバージョン、画面の配置、列数、再現手順、期待した位置と実際の位置があると調査に役立ちます。

[貢献方法](CONTRIBUTING.md) · [貢献者契約](CLA.md)

---

<a name="license"></a>

## ソースコードとライセンス

個人の非商用利用は無料です。商用利用には別途ライセンスが必要です。ソースコードは **PolyForm Noncommercial License 1.0.0** で提供されます。企業内での導入や商用製品への組み込みについては商用ライセンスをご確認ください。

[非商用ライセンス](LICENSE) · [商用ライセンス](COMMERCIAL-LICENSE.md)
