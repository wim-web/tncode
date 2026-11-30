---
name: dev-build
description: tncode の Dev 版（dist/tncode Dev.app）をこの checkout からビルドし、開けるリンクを返信に貼る。「dev-build」「Dev 版をビルド」「Dev 版で試したい」などで使う。
---

# Dev 版をビルドしてリンクを貼る

この checkout の中身で `tncode Dev.app` を作り、ユーザーがクリックして開けるリンクを返信に貼る。アプリは起動しない（AGENTS.md の「実機テストは止めている」）。

## 手順

1. リポジトリの直下で `./scripts/build-app.sh --dev` を実行する。リリース構成なので数分かかる。コマンドの時間切れで途中で止めないように走らせ、終わるまで待つ（Claude Code なら Bash の `run_in_background` で走らせ、T3 Code の中なら `t3_background_wait` で待つ）。
2. 失敗したら、出力の最後のエラーを読んで報告する。この checkout の変更で直せるものは直してからビルドし直す。
3. 成功すると、出力の最後の行が作ったアプリの絶対パスになる（例: `/…/dist/tncode Dev.app`）。
4. 起動中の Dev 版があるかを `pgrep -lf 'tncode Dev\.app/Contents/MacOS/tncode( |$)'` で調べる。Dev 版はどの checkout で作っても bundle ID が同じなので、古い Dev 版が動いたままだと新しい方を開いても古い方が前に出るだけになる。

## 返信

最後の返信に、3 のパスでリンクを貼る。パスにスペースがあるので、リンク先は `<` と `>` で囲む。囲まないとリンクが壊れる。

```markdown
[tncode Dev.app](</Users/…/dist/tncode Dev.app>)
```

リンクのあとに、次を短く添える。

- ビルドした branch と commit（`git log -1 --oneline`）。commit していない変更も入っていれば、そう書く
- 4 で起動中の Dev 版が見つかったら、終了してから開くこと
- このスレッドで変えた内容のうち、実機でしか確かめられない点があれば、その一覧

## しないこと

- ビルドしたアプリを `open` などで起動する
- `dist/` を消す。ユーザーがリンクから開くので残す
- `--install` を付ける。Dev 版は checkout の `dist/` にだけ置く
