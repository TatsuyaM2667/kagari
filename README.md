# kagari と saguri

**kagari** は Arch Linux と Chimera Linux 向けのブラウザ、**saguri** はそれに組み込まれた独自の検索エンジンです。
saguri は自分でページを巡回し、自分の PC に索引を作ります。外部の検索サービスは使いません。

| 部分 | 言語 | 場所 |
|---|---|---|
| ブラウザ本体（ウィンドウ、タブ、履歴、広告ブロック） | Zig | `browser/` |
| 検索エンジン（クローラー、索引、ランキング、検索画面） | Odin | `search/saguri/`、`search/text/` |
| 検索画面の強調表示 | Odin → WebAssembly | `search/wasm/` |
| 文字列検索、小文字化、BM25 の計算 | x86-64 アセンブラ (SSE2) | `asm/` |

ページの描画には WebKitGTK 6.0 を使います。

ドキュメント: https://kagari-etd.pages.dev （ソースは `site/`、`make site` で作れます）

## 入れ方

### Arch Linux

```sh
sudo pacman -S --needed base-devel webkitgtk-6.0 curl zig odin noto-fonts-cjk
cd packaging/arch && makepkg -si
```

### Chimera Linux

Chimera には Odin のパッケージがなく、Zig はレシピがあるだけでバイナリ配布の対象外です。
`tools/toolchain.sh` が両方の公式ビルドをこのフォルダの中（`.toolchain/`）に取得します。システムには入りません。

```sh
doas apk add base-devel gmake pkgconf clang curl curl-devel webkitgtk4-devel fonts-noto-sans-cjk
tools/toolchain.sh
gmake
doas gmake install
```

管理者権限を使わず自分だけに入れるなら、最後の行の代わりに `gmake install PREFIX=$HOME/.local` を実行します。

Arch でも、`zig` や `odin` の版が合わないときは同じ方法が使えます。`.toolchain/` があればそちらが優先されます。

確認済みの版は Zig 0.15.2、0.16.0、0.17.1 と Odin dev-2026-10、dev-2026-12 です（Arch の 2026 年 12 月時点の版は Zig 0.17.1 と Odin dev-2026-10）。

## 使い方

最初は索引が空です。次のどれかで中身を加えます。

- サイトを開き、メニューの「このサイトを巡回…」（最大 200 ページ、1 秒に 1 ページ）
- 開いているページだけなら「このページを索引に追加」（Ctrl+Shift+S）
- 手元の文書は「フォルダを索引に追加…」（txt、md、html、org、rst、adoc、tex）

アドレスバーに語を入れると saguri で検索します。`example.com` のような入力はアドレスとして開きます。
アドレスに見える語を検索したいときは、先頭に `?` を付けます。

### 検索式

| 書き方 | 意味 |
|---|---|
| `検索 エンジン` | 両方の語を重視して探す |
| `"検索エンジン"` | この並びを含むものだけ |
| `-広告` | 含むものを除く |
| `site:example.com` | このサイトだけ（サブドメインを含む） |
| `type:local`、`type:web` | PC 内の文書だけ、Web だけ |

全角と半角、カタカナとひらがな、大文字と小文字、英語の単数形と複数形は区別しません。

### 端末から

```sh
saguri crawl --max 2000 --scope domain https://wiki.archlinux.jp
```

```sh
saguri index ~/Documents
```

```sh
saguri search 'pacman "ミラーリスト"'
```

すべてのコマンドは `saguri help` で見られます。定期的に更新したいときは、`saguri index` を cron などから実行します。

### おもなキー

Ctrl+T 新しいタブ、Ctrl+W 閉じる、Ctrl+Shift+T 開き直す、Ctrl+L アドレスバー、Ctrl+F ページ内検索、
Ctrl+D ブックマーク、Ctrl+H 履歴、Ctrl+Shift+N プライベートウィンドウ、F12 開発者ツール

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
| 検索の索引 | `~/.local/share/saguri/` |
| 履歴、ブックマーク、Cookie | `~/.local/share/kagari/` |
| 拡張機能とその保存データ | `~/.local/share/kagari/extensions/` |
| 追加の広告ブロック一覧 | `~/.config/kagari/filters/*.txt` |

標準の広告ブロック一覧は小さいので、強く防ぎたいときは EasyList などのファイルを `filters/` に置いてください。
変換できない規則は読み飛ばします。

## 仕組みと制限

- 検索画面は `saguri serve` が Unix ソケットで提供し、`saguri://` として表示します。ポートを開かず、Web サイトからは読めません。
  `saguri serve --port 7878` を使うと他のブラウザでも検索できますが、同じ PC の他の利用者からも見えるようになります。
- クローラーは robots.txt と `noindex`、`nofollow` に従い、1 つのホストには同時に 1 本しか接続しません。
  家庭内や社内のアドレスには、`--allow-private` を付けない限り接続しません。
- クローラーは JavaScript を実行しません。スクリプトで本文を作るサイトは、開いてから「このページを索引に追加」を使ってください。
- 検索できるのは索引に加えたページだけです。
- 日本語は辞書を使わず 2 文字ずつに区切ります。新語に強い代わりに、短い語では無関係な文書が混ざることがあります。
- PDF と Office 文書には対応していません。
- プライベートウィンドウの履歴と Cookie は残りません。ただし、そこで「索引に追加」を選んだページは索引に残ります。

## 開発

```sh
make test
```

テストには Python 3 と clang が必要です（ビルドだけなら不要です）。アセンブラと移植版の一致、`browser/src/c.zig` の宣言と実際のヘッダーの一致、
手元の HTTP サーバーに対する巡回などを確かめます。
拡張機能は `make test-extension` で、本物のブラウザを隔離した環境で起動して確かめます（画面が必要です）。
