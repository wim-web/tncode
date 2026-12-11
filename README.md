# tncode

ローカルのプロジェクトで Pi と会話する macOS ネイティブアプリ（Swift／SwiftUI）。画面は [T3 Code](https://github.com/pingdotgg/t3code) v0.1.12 を手本にしている。

tncode は T3 Code の非公式な派生プロジェクトで、T3 Tools Inc. とは関係がなく、承認も受けていない。

## ビルドして開く

Xcode（Swift 6.2 以降）と Node.js 22.19 以降・npm を用意し、リポジトリの直下で実行する。

```sh
./scripts/build-app.sh
open dist/tncode.app
```

`--install` を付けると `dist` ではなく `~/Applications/tncode.app` に入れる。checkout を消しても残り、Spotlight から開ける。入れ先の tncode が起動中なら入れ替えずに止まるので、終了してから入れ直す。

main に merge されると、GitHub Actions がビルドして [Releases](https://github.com/wim-web/tncode/releases) に置く。正式版はサイドバー下の右端にある更新ボタン（設定 → 情報 → バージョンも同じ）から新しい版をダウンロードし、再起動して入れ替わる。バージョンは commit の日付と短いハッシュ（例: `2026.12.07-7b22839`）。Dev 版は自分では更新しない。

tncode を使いながら手元の変更を試すときは、`--dev` を付けて Dev 版を作る。Dev 版（`dist/tncode Dev.app`）は bundle ID・データフォルダ（`~/.tncode-dev`）・リンクの scheme（`tncode-dev://`）が別なので、release 版を閉じずに並べて起動できる。新しいビルドを最初に起動したとき、release 版のスレッドと設定（`~/.tncode` と外観などの設定）を写す。Dev 版で変えた内容は次のビルドまで残る。サイドバーの上部と送信ボタンには T3 Code の Dev 版と同じアートワークが出る（設定 → 外観 → インターフェース → 詳細設定 → 環境の識別で、バージョン表示やなしに変えられる）。worktree は写さないので、写したスレッドは両方の版で同じ checkout を開く（Dev 版でそこのファイルを変えると release 版にも出る）。

```sh
./scripts/build-app.sh --dev
open "dist/tncode Dev.app"
```

使い方は [docs/guide.md](docs/guide.md) にある。

## 構成

| パス | 中身 |
|---|---|
| [Sources](Sources) · [Tests](Tests) | アプリのソースとテスト |
| [Sidecar](Sidecar) | Pi を動かす補助プロセス（Node.js） |
| [Remote](Remote) | スマートフォンから開くリモートアクセスの画面とサーバー（TypeScript・TanStack Start） |
| [Localization](Localization) | 英語・日本語の文言 |
| [scripts](scripts) | ビルドと検証のスクリプト |
| [reference](reference) | 手本にした T3 Code の画面仕様 |
| [ThirdPartyNotices](ThirdPartyNotices) | T3 Code の MIT License と Lucide の ISC License |
