---
name: release-install
description: tncode の正式版（release 版）をこの checkout からビルドし、~/Applications/tncode.app を入れ替える。ユーザーが正式版のビルドとインストールを頼んだときだけ使う。
---

# 正式版をビルドして ~/Applications に入れる

この checkout の中身で `tncode.app` を作り、ユーザーが普段使っている `~/Applications/tncode.app` と入れ替える。AGENTS.md は `--install` を禁じているが、ユーザーが頼んだときだけの例外として付ける。アプリは起動しない。

## 手順

1. ビルドする中身を確かめる。`git log -1 --oneline` と `git status --short` を見て、`git fetch --quiet origin main` のあと `git rev-list --count HEAD..origin/main` で origin/main より遅れている commit の数を数える。ここでは止めずに、返信で伝える。
2. リポジトリの直下で `./scripts/build-app.sh --install` を実行する。リリース構成なので数分かかる。コマンドの時間切れで途中で止めないように走らせ、終わるまで待つ（Claude Code なら Bash の `run_in_background` で走らせ、T3 Code の中なら `t3_background_wait` で待つ）。
3. `…/Applications/tncode.app is running. Quit it, then run this again.` で止まったら、正式版の tncode が起動中で入れ替えられない。こちらで終了させず、ユーザーに終了してもらってから、もう一度このスキルを使うよう伝える。ビルドの途中でこれが出たときも、`~/Applications` の中身は前のまま残っている。
4. ほかのエラーで失敗したら、出力の最後のエラーを読んで報告する。`~/Applications` の中身は前のまま残っている。
5. 成功すると、出力の最後の行が入れたアプリの絶対パスになる（`/Users/…/Applications/tncode.app`）。

## 返信

最後の返信に、5 のパスでリンクを貼る。

```markdown
[tncode.app](</Users/…/Applications/tncode.app>)
```

リンクのあとに、次を短く添える。

- ビルドした branch と commit
- commit していない変更が入っていれば、そう書く
- 1 で origin/main より遅れていたら、その commit 数。main に入った変更の一部が入っていないことになる

## しないこと

- 起動中の tncode を終了させる（`kill`、`osascript` の quit など）
- 入れたアプリを `open` などで起動する
