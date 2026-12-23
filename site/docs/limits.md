# 制限と困ったとき

## 動作を確認した範囲

今の画面の動作は、Chimera Linux と WebKitGTK 2.54.5（Wayland）で確認しました。縦バーになる前の版は、Ubuntu 24.04 と WebKitGTK 2.52.6（X11）でも確認しています。

> Arch Linux の実機では、ブラウザ本体の動作をまだ確認していません。

| 内容 | 状態 |
|---|---|
| Arch と同じ版の Zig と Odin でのビルドとテスト | 確認済み（Ubuntu 上） |
| saguri での索引の作成と検索 | 確認済み（Chimera の公式イメージ） |
| Arch での `makepkg` | 未確認 |
| Chimera でのビルド、テスト、ブラウザの起動 | 確認済み（実機、Zig 0.15.2） |
| Firefox の拡張機能 | Chimera と Zig 0.15.2 で確認済み |
| 日本語入力、動画と音声、印刷 | 未確認 |

## できないこと

- 拡張機能は、通信の遮断と書き換えができません。詳しくは [Firefox の拡張機能](/browser#Firefox-の拡張機能) を見てください。
- 検索先を画面から変えることはできません。変えるには、`browser/src/address.zig` の `search` と `browser/src/pages.zig` の `home` を書き換えてビルドします。

## saguri の制限

- 検索できるのは、索引に加えたページと文書だけです。何も出ないときは `saguri stats` で件数を確かめ、0 件なら [saguri コマンド](/cli) の `crawl` か `index` で中身を加えてください。
- 巡回では JavaScript を実行しません。スクリプトで本文を作るサイトは巡回できません。
- robots.txt で断られているサイトは巡回できません。
- 自宅や社内のサイトの巡回には `--allow-private` が必要です。
- PDF と Office 文書は読めません。
- 1 つの文書から索引に入れる本文は 200 KB までです。

## ビルドが失敗する

Zig と Odin は版ごとの違いが大きい言語です。まず [確認済みの版](/install#Zig-と-Odin-の版が合わないとき) に合わせてください。

```sh
tools/toolchain.sh
```

それでも失敗するときは、表示された内容を添えて [GitHub](https://github.com/TatsuyaM2667/kagari/issues) で知らせてください。
