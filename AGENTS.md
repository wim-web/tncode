# エージェント向けの決まり

## 実機テストは止めている

ユーザーが再開を指示するまで、ビルドしたアプリを起動して確かめる実機テストはしない。ユーザーが使っている画面にウィンドウが出たり消えたりし、キーボードの入力先やマウスカーソルを奪うため。バックグラウンド用のシナリオでもウィンドウと Dock アイコンは出る。

使ってよい確認:

- `swift build`、`swift build --build-tests`
- `swift test`（`--filter` 付きも含む）。ウィンドウを作るテストは、`TNCODE_TEST_DESKTOP=dedicated` がないと最初に skip する
- `node scripts/verify-headless.mjs`（ウィンドウを作らないテストをすべて走らせ、ウィンドウを作るテスト以外の skip を失敗にする）
- `./scripts/build-app.sh` でのビルド（起動はしない。`--install` は付けない。ユーザーが使っている `~/Applications` のアプリを入れ替えるため。ユーザーが正式版のインストールを頼んだときだけ、`release-install` スキルに従って付ける）
- Dev 版のビルドは `dev-build` スキルに従う（ビルドして、開けるリンクを返信に貼る）

しないこと:

- `dist/tncode.app`、`dist/tncode Dev.app`、`~/Applications` に入れたアプリやその実行ファイルを起動するスクリプト、`scripts/ax.swift`（`.build/ax`）でアプリを操作するスクリプトを実行する。`verify-app.mjs` とそのすべてのシナリオ（`--*-only` も含む）、`verify-commit-generation.mjs`、`verify-default-telemetry.mjs`、`verify-draft-links.mjs`、`verify-file-drops.mjs`、`verify-native-paste.mjs`、`verify-side-chat.mjs`、`verify-sidebar-thread-pointer.swift`、`verify-startup-recovery.mjs`、`verify-stop-retry.mjs`、`verify-text-attachment-save.mjs`、`verify-welcome-projects.mjs` などが当たる
- `open` などでビルドしたアプリを開いて、見た目や動きを確かめる
- ガードを抜けるために `TNCODE_TEST_DESKTOP=dedicated` を設定する

実機でしか確かめられない変更は、作業の報告で「実機では確認していない項目」として挙げる。

## ウィンドウを作るテストを書くとき

`NSWindow` や `NSPanel` を作るテスト、`finishLaunching()` を呼ぶテストは、テスト関数の最初の行で `try requireTestDesktop()` を呼ぶ（`Tests/tncodeTests/TestDesktop.swift`）。ウィンドウを作るヘルパーや fixture の初期化でも、ウィンドウより前に呼ぶ。ウィンドウを画面の外に置いても、キーの入力先、シート、メニュー、ポップオーバー、子ウィンドウはユーザーの画面とキーボードに届く。`TNCODE_DESIGN_SNAPSHOTS` 用のオフスクリーン描画だけは `DesignSnapshotSession.open()` を使う。

## ルールと強制手段

| ルール | 強制手段 |
| --- | --- |
| 実機スクリプトと `scripts/ax.swift` は `TNCODE_TEST_DESKTOP=dedicated` なしで動かさない | `scripts/fixtures/desktop-session.mjs` と `scripts/ax.swift` の無条件ガード + `scripts/check-repo.mjs`（`verify-headless.mjs` / CI） |
| ウィンドウを作るテストと `finishLaunching()` を呼ぶテストは冒頭で `try requireTestDesktop()` を呼ぶ。ヘルパーでも生成前に呼ぶ（スナップショットは `DesignSnapshotSession.open()`） | `Tests/tncodeTests/TestDesktop.swift` と `scripts/check-repo.mjs`。静的チェックは直接の生成、明示的な `.init`、ウィンドウサブクラスの `self.init(contentRect:)` と `super.init(contentRect:)` を検査する |
| `.keyDown` 監視は `WindowKeyMonitor` を経由して `T3PopupStack` を守る | `Sources/tncode/WindowKeyMonitor.swift` + `scripts/check-repo.mjs`（`verify-headless.mjs` / CI） |
| 文字のフォントは `t3Font`・`t3CodeFont`・`t3BodyText`・`t3GlyphFont`・`T3Typography` を通し、設定の Typography（ファミリーとサイズ）に従わせる。`.font(.system(...))`、`.font(.caption)` などや `NSFont.systemFont(ofSize:)` を直接使わない | `Sources/tncode/T3Typography.swift` + `scripts/check-repo.mjs`（`verify-headless.mjs` / CI） |
| チャットの遅延スタック（トランスクリプト、サイドチャット、スレッドパネル）の行では、選択できる文字を `SelectableTranscriptText`・`TranscriptProseText`・`TranscriptTableText` で出す。SwiftUI の `.textSelection(.enabled)` は使わない。行に重なる AppKit のテキストフィールドと遅延スタックが互いのレイアウトを無効にし続け、メインスレッドが空かずキー入力が遅れる | `Sources/tncode/SelectableTranscriptText.swift` + `scripts/check-repo.mjs`（`verify-headless.mjs` / CI）。オフスクリーンでは `TypingLayoutTests`（`TNCODE_DESIGN_SNAPSHOTS`）が行を調べる |
| 返信の中で続く段落・見出し・リストは、ブロックごとのビューに分けず `TranscriptProseText` の1つのテキストビューで出す。表もセルごとのビューに分けず `TranscriptTableText` の1つのテキストビューで出す。SwiftUI は行の中のビューを1つずつ測って配置するので、ビューの数だけ行を作る時間が延びる | `Sources/tncode/TranscriptProseText.swift`・`Sources/tncode/TranscriptTableText.swift` + `TranscriptProseTextTests`・`TranscriptTableTextTests`（`verify-headless.mjs` / CI）。行を作る時間は `TranscriptRowCostTests`（`TNCODE_DESIGN_SNAPSHOTS`）で測る |
| 拡大・縮小しながら出入りする演出は `t3ScaleTransition` を通し、`.transition` に `.scale` を直接書かない。SwiftUI は中の AppKit ビューも一緒に拡大するので、その途中で配置されたスクロールビューやフォーカス中の入力欄は、拡大が終わっても半端な位置に残り、等倍ディスプレイで文字がにじむ。`t3ScaleTransition` は拡大が終わった時点でそれらをピクセルの境界に戻す | `Sources/tncode/ScaleTransition.swift` + `scripts/check-repo.mjs`（`verify-headless.mjs` / CI）。オフスクリーンでは `SettingsPixelAlignmentTests`（`TNCODE_DESIGN_SNAPSHOTS`）が設定画面のスクロール位置と検索欄を調べる |
| `Localization/ja.lproj/Localizable.strings` に構文誤り・重複・書式指定子不一致・未訳キーを残さない | `scripts/check-repo.mjs`（`plutil -lint`・重複・書式・`Sources/tncode` 照合、`verify-headless.mjs` / CI） |
| デバイス設定の変更検出とリセットは所有者ごとの単一テーブルから導く | `AppearanceSettings.defaultSettings` / `Workspace.deviceDefaultSettings` / `SettingsView.localDeviceSettings` + `AppearanceSettingsTests` |
| 編集中の下書きは開いた時点のサイドバー表示とタイトルを保ち、最初の送信で行を表示する | `WorkspaceModel` が `OpenDraftListing` を保持し、サイドバーの両レイアウトとキーボード移動に同じ表示判定を使う。`ComposerDraftTests` で検証する |
| Sidecar の実行ファイルとテストを手書き配列で同期しない | `scripts/fixtures/sidecar-files.mjs` と `scripts/build-app.sh` の自動列挙 |
| ネイティブエージェントのモデル設定と利用制限の対応状況をアプリまで届ける | Codex・Claude・Copilot のテストで `assertPublishedStatus` がアダプターの公開項目と `agent-status.mjs` の出力を照合する |
| PR でヘッドレス検証と静的チェックをすべて通す | `.github/workflows/verify.yml`（ローカルと同じ `node scripts/verify-headless.mjs`） |
| `./scripts/build-app.sh --install`（`release-install` スキルで頼まれたとき以外）、`open`、`TNCODE_TEST_DESKTOP=dedicated` でのガード回避をしない | エージェント判断ルール（上記「実機テストは止めている」） |
