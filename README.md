# kagari

**kagari** は Arch Linux と Chimera Linux 向けの、小さなブラウザです。左にアイコンだけの細い縦バーがあり、アドレス欄は使うときだけ浮かびます。
検索には軽い DuckDuckGo Lite を使います。Firefox の拡張機能と、Firefox アカウントでの同期が使えます。

| 部分 | 言語 | 場所 |
|---|---|---|
| ブラウザ本体（ウィンドウ、タブ、履歴、広告ブロック） | Zig | `browser/` |
| 文字列検索、小文字化 | x86-64 アセンブラ (SSE2) | `asm/` |
| 自作の検索エンジン saguri（ブラウザからは独立） | Odin | `search/` |

ページの描画には WebKitGTK 6.0 を使います。

ドキュメント: https://kagari-etd.pages.dev （ソースは `site/`、`make site` で作れます）

## 入れ方

### Arch Linux

AUR の [kagari-git](https://aur.archlinux.org/packages/kagari-git) から入れます。

```sh
paru -S kagari-git
```

AUR ヘルパーを使わないときは、`git clone https://aur.archlinux.org/kagari-git.git` のあと、そのフォルダで `makepkg -si` を実行します。

### Chimera Linux

Chimera には Odin のパッケージがなく、Zig はレシピがあるだけでバイナリ配布の対象外です。
`tools/toolchain.sh` が両方の公式ビルドをこのフォルダの中（`.toolchain/`）に取得します。システムには入りません。

```sh
doas apk add base-devel gmake pkgconf clang curl webkitgtk4-devel fonts-noto-sans-cjk
tools/toolchain.sh
gmake
doas gmake install
```

管理者権限を使わず自分だけに入れるなら、最後の行の代わりに `gmake install PREFIX=$HOME/.local` を実行します。

Arch でも、`zig` や `odin` の版が合わないときは同じ方法が使えます。`.toolchain/` があればそちらが優先されます。

確認済みの版は Zig 0.15.2、0.16.0、0.17.1 と Odin dev-2026-10、dev-2026-12 です（Arch の 2026 年 12 月時点の版は Zig 0.17.1 と Odin dev-2026-10）。

## 使い方

Ctrl+L か検索のアイコンでアドレス欄を出します。語を入れると検索し、`example.com` のような入力はアドレスとして開きます。
アドレスに見える語を検索したいときは、先頭に `?` を付けます。検索した語は DuckDuckGo に送られます。

検索先はメニューの「検索先」で選べます。一覧にないものは、検索語の前までのアドレスを `~/.config/kagari/search` に書きます。

### おもなキー

Ctrl+T 新しいタブ、Ctrl+W 閉じる、Ctrl+Shift+T 開き直す、Ctrl+L アドレス欄、Ctrl+F ページ内検索、
Ctrl+D ブックマーク、Ctrl+H 履歴、Ctrl+1〜9 番号のタブ、Ctrl+M タブの音を消す、Ctrl+Shift+N プライベートウィンドウ、F12 開発者ツール

## Firefox アカウント

メニューの「Firefox アカウント」からログインすると、ブックマーク、履歴、開いているタブを、Firefox や Zen などと同期します。起動時、ブックマークを変えたとき、そのあとは 10 分ごとに自動で行います。ほかの端末で開いているタブは、メニューの「ほかの端末のタブ」で見られます。

- 同期データはこの PC で暗号化してから送るので、Mozilla も中身を読めません。鍵とログインの情報は `account.json` に、本人だけが読める設定で置きます。このファイルは人に渡さないでください
- kagari で付けたブックマークは、Firefox の「他のブックマーク」に入ります。kagari で外すと、ほかの端末からも消えます
- パスワード、拡張機能、設定は同期しません。ブックマークのフォルダ分けは、kagari の画面には出ません
- 履歴を消しても、ほかの端末の履歴は消えません
- 先に Firefox などで一度同期したアカウントが必要です。パスキーではなく、パスワードでログインしてください

> この機能は Mozilla の公認ではありません。Firefox と同じ公開 id で接続するので、アカウントの画面には Firefox として出ることがあります。Mozilla 側の変更で、予告なく使えなくなるおそれがあります。

## Firefox の拡張機能

Ctrl+Shift+A で一覧を開き、Firefox に入っているもの、`.xpi` ファイル、表示中の addons.mozilla.org のアドオンから追加できます。
更新は自動では行いません。同じ拡張機能をもう一度追加すると、保存データを残したまま入れ替わります。

使えないもの:

- 通信の遮断と書き換え（`webRequest`、`declarativeNetRequest`）。uBlock Origin などは要素を隠す機能だけが働きます。通信の遮断には kagari の広告ブロックを使ってください。
- Cookie の読み書き、サイドバー、ショートカットキー、PC のアプリとの連携（native messaging）
- iframe の中への `executeScript` と `insertCSS`（manifest で指定したスクリプトは iframe でも動きます）
- プライベートウィンドウ

## データの場所

| 内容 | 場所 |
|---|---|
| 履歴、ブックマーク、Cookie | `~/.local/share/kagari/` |
| 拡張機能とその保存データ | `~/.local/share/kagari/extensions/` |
| 追加の広告ブロック一覧 | `~/.config/kagari/filters/*.txt` |

標準の広告ブロック一覧は小さいので、強く防ぎたいときは、メニューの「広告ブロック一覧を取得・更新」で EasyList と日本語向けの一覧を取り込んでください。
ほかの一覧は `filters/` に置けます。変換できない規則は読み飛ばします。

## saguri

自分で集めたページと文書だけを探す検索エンジンです。以前はブラウザに組み込んでいましたが、今は端末から使う独立した道具です。
作るには Odin と libcurl（Arch は `odin` と `curl`、Chimera は `curl-devel`）が必要です。`make saguri` で `build/saguri` ができます。使い方は `build/saguri help` と `site/docs/cli.md` にあります。

## 開発

```sh
make test
```

テストには Python 3 と clang が必要です（ビルドだけなら不要です）。アセンブラと移植版の一致、`browser/src/c.zig` の宣言と実際のヘッダーの一致、
手元の HTTP サーバーに対する巡回などを確かめます。
拡張機能は `make test-extension`、同期は `make test-sync` で、本物のブラウザを隔離した環境で起動して確かめます（画面が必要です）。

## ライセンス

GPL-3.0-or-later です。全文は `LICENSE` にあります。
