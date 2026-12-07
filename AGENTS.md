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

## 固まった・重い・動きがおかしいという報告を調べるとき

tncode は自分のしたことを、データフォルダの `diagnostics` に残す（正式版は `~/.tncode/diagnostics`、Dev 版は `~/.tncode-dev/diagnostics`）。まずここを読む。ファイルを読むだけなので、実機テストの決まりには当たらない。

| 置き場所 | 中身 |
| --- | --- |
| `log.ndjson`（あふれた分は `log.previous.ndjson`） | アプリがしたことを起きた順に 1 行ずつ。起動と終了、開いたスレッド、ヘルパー（`agent-worker.mjs` など）の起動・届いた出来事・送った指示の型名・stderr・終了コード、エージェントが知らせてきた「いましていること」、画面に出したエラー、アプリ自身の処理の回数と時間（`category` が `activity` の行）、見張りが気づいたこと。起きたときに書くので、固まっても強制終了しても残る |
| `reports/<日時>-<理由>/` | その時点の記録。`sample.txt` はアプリの全スレッドのスタック（macOS の `sample`）、`processes.txt` はアプリが起動したエージェントとそのコマンドの一覧（CPU、経過時間）、`report.json` は理由とログの直近の行 |
| `running.json` | アプリが動いている間だけある。残っていれば、前回は強制終了かクラッシュ |

レポートの理由は 4 つ。`manual` 以外はアプリが自分で保存する。

- `unresponsive`: メインスレッドが 5 秒応答しない
- `sluggish`: メインスレッドが直近 30 秒のうち 10 秒、CPU コアの半分以上を使っている（入力がもたつくとき）
- `busy`: アプリが 30 秒続けて CPU コア 1 つ分を使い切っている（どのスレッドでも）
- `manual`: Help メニューの「診断レポートを保存」。上のどれにも当たらないのに動きがおかしいときの、最後の手段

読み方。

- `report.json` に `lasted` がないレポートは、治る前にアプリが終了された（強制終了を含む）
- `log.ndjson` の `thread` はスレッドの ID。`count` と `until` は、同じ出来事が続いた回数と最後の時刻
- 返答が来ないスレッドは、ログをそのスレッドの ID で絞る。`was sent SendPrompt` のあと `sent finished …` がなければターンは終わっていない。最後の `sent activity: …` が、エージェントがそのときしていたこと。`exited …` や `stderr:` があればヘルパーが落ちている
- `category` が `activity` の行は、アプリ自身の処理を数えたもの（`DiagnosticActivity`）。メインスレッドが動いていた時間と、その間に何が何回走り、何秒かかったかが出る
  - `In 10.0 seconds the main thread was busy for …. Ran: <処理> <回数> times (<秒> s), …` は 10 秒ごとのまとめ。メインスレッドが 1 秒以上動いたか、同じ処理が 500 回以上走ったときだけ書く
  - `The main thread worked for … seconds without a break. Ran: …` は、メインスレッドが 0.25 秒以上休まず動いた 1 回分
  - ループしていると、`busy for 10.0` が続き、`it is still in a stretch that began … seconds ago` の秒数が伸び、同じ処理（`SelectableTranscriptText.updateNSView` など）が何万回と出る。その処理の名前が、ループの通り道
  - `Nothing the app counts ran.` は、数えている処理を 1 つも通らずにメインスレッドが止まっている。このときは次の行を読む
- `The main thread's call stacks, from … samples: mostly under A > B > C. Below that, most often: …. The app's own functions in them: …` は、レポートを保存したときのメインスレッドのスタックの要約。`mostly under` はサンプルの半分以上が通っていた呼び出しの並び、`Below that` はその先でよく出たフレームワークの関数、`The app's own functions` はアプリ自身の関数と、それが出たサンプル数。数えている処理を通らないループ（フレームワークの中だけで回るもの、1 つの関数から戻らないもの）も、この行で場所がわかる
- `The run before this one … did not quit normally.` の行は、前回が強制終了かクラッシュだったことを示す。macOS のクラッシュレポートがあれば、そのパスも同じ行にある
- 見張りはメインスレッドの外で動く。メインスレッドが止まっていてもレポートは保存される

新しい処理を足すときは、あとから追えるようにログへ残す。

- 出来事（始めた、終わった、失敗した）は `DiagnosticLog.shared.note`。ヘルパーに送る指示は型名だけを書き、中身（プロンプトや鍵）は書かない
- メインスレッドで動く処理は `DiagnosticActivity.shared.measure("<名前>") { … }`（または `begin` と `end`）で囲む。回数とかかった時間がまとめの行に出て、そこから戻らないときは見張りの行に名前が出る
- 画面を組み立てる関数（`some View` を返すもの）は、最初の行に `let _ = DiagnosticActivity.shared.count("<型>.<名前>")` を書く。1 回 0.1 マイクロ秒に満たない
- 変更を知らせるクラス（`ObservableObject`）は、`init` の最後で `countChanges(as: "<型> change")` を呼ぶ
- 名前は種類ごとに固定の文字列にする。ID や本文を混ぜない（種類の数だけ行が増える）

## ルールと強制手段

| ルール | 強制手段 |
| --- | --- |
| 実機スクリプトと `scripts/ax.swift` は `TNCODE_TEST_DESKTOP=dedicated` なしで動かさない | `scripts/fixtures/desktop-session.mjs` と `scripts/ax.swift` の無条件ガード + `scripts/check-repo.mjs`（`verify-headless.mjs` / CI） |
| ウィンドウを作るテストと `finishLaunching()` を呼ぶテストは冒頭で `try requireTestDesktop()` を呼ぶ。ヘルパーでも生成前に呼ぶ（スナップショットは `DesignSnapshotSession.open()`） | `Tests/tncodeTests/TestDesktop.swift` と `scripts/check-repo.mjs`。静的チェックは直接の生成、明示的な `.init`、ウィンドウサブクラスの `self.init(contentRect:)` と `super.init(contentRect:)` を検査する |
| `.keyDown` 監視は `WindowKeyMonitor` を経由して `T3PopupStack` を守る | `Sources/tncode/WindowKeyMonitor.swift` + `scripts/check-repo.mjs`（`verify-headless.mjs` / CI） |
| 文字のフォントは `t3Font`・`t3CodeFont`・`t3BodyText`・`t3GlyphFont`・`T3Typography` を通し、設定の Typography（ファミリーとサイズ）に従わせる。`.font(.system(...))`、`.font(.caption)` などや `NSFont.systemFont(ofSize:)` を直接使わない | `Sources/tncode/T3Typography.swift` + `scripts/check-repo.mjs`（`verify-headless.mjs` / CI） |
| チャットの遅延スタック（トランスクリプト、サイドチャット、スレッドパネル）の行では、選択できる文字を `SelectableTranscriptText` で出す。SwiftUI の `.textSelection(.enabled)` は使わない。行に重なる AppKit のテキストフィールドと遅延スタックが互いのレイアウトを無効にし続け、メインスレッドが空かずキー入力が遅れる | `Sources/tncode/SelectableTranscriptText.swift` + `scripts/check-repo.mjs`（`verify-headless.mjs` / CI）。オフスクリーンでは `TypingLayoutTests`（`TNCODE_DESIGN_SNAPSHOTS`）が行を調べる |
| ヘルパーの stderr と終了コード、画面に出したエラーを捨てずに診断ログへ残す。ヘルパーに送る指示は型名だけを残す | `PiJSONProcess`・`ToastCenter`・`WorkspaceModel.error` が `DiagnosticLog` に書く。`DiagnosticsTests` で検証する |
| UI のフレームワークから呼ばれる関数は、最初の行で自分を数える（`DiagnosticActivity.shared.count("<型>.<名前>")`）。対象は、`some View` を返す関数とプロパティ、画面部品の `makeNSView`・`updateNSView`・`dismantleNSView`・`sizeThatFits`、レイアウトの `sizeThatFits`・`placeSubviews`、`Shape` の `path(in:)`、`PreferenceKey` の `reduce`、`NSView` の `layout()`・`viewDidMoveToWindow()`。`ObservableObject` のクラスは `countChanges(as:)` で変更を数える。画面の組み立てやレイアウトが終わらないとき、呼ばれ続けるのがこれらで、その回数がログでループと場所を示す | `Sources/tncode/DiagnosticActivity.swift` + `scripts/check-repo.mjs`（`verify-headless.mjs` / CI） |
| `Localization/ja.lproj/Localizable.strings` に構文誤り・重複・書式指定子不一致・未訳キーを残さない | `scripts/check-repo.mjs`（`plutil -lint`・重複・書式・`Sources/tncode` 照合、`verify-headless.mjs` / CI） |
| デバイス設定の変更検出とリセットは所有者ごとの単一テーブルから導く | `AppearanceSettings.defaultSettings` / `Workspace.deviceDefaultSettings` / `SettingsView.localDeviceSettings` + `AppearanceSettingsTests` |
| 編集中の下書きは開いた時点のサイドバー表示とタイトルを保ち、最初の送信で行を表示する | `WorkspaceModel` が `OpenDraftListing` を保持し、サイドバーの両レイアウトとキーボード移動に同じ表示判定を使う。`ComposerDraftTests` で検証する |
| Sidecar の実行ファイルとテストを手書き配列で同期しない | `scripts/fixtures/sidecar-files.mjs` と `scripts/build-app.sh` の自動列挙 |
| ネイティブエージェントのモデル設定と利用制限の対応状況をアプリまで届ける | Codex・Claude・Copilot のテストで `assertPublishedStatus` がアダプターの公開項目と `agent-status.mjs` の出力を照合する |
| PR と `main` でヘッドレス検証と静的チェックをすべて通す | `.github/workflows/verify.yml`（ローカルと同じ `node scripts/verify-headless.mjs`） |
| `./scripts/build-app.sh --install`（`release-install` スキルで頼まれたとき以外）、`open`、`TNCODE_TEST_DESKTOP=dedicated` でのガード回避をしない | エージェント判断ルール（上記「実機テストは止めている」） |
