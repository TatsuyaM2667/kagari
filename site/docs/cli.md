# saguri コマンド

**saguri** は、自分で集めたページと文書を端末から探す道具です。ブラウザの kagari からは独立しています。

## 作る

[kagari のソース](/install) のフォルダで作ります。Odin と libcurl が必要です。Arch では `odin` と `curl`、Chimera では `curl-devel` を入れ、Odin は `tools/toolchain.sh` で取得します。

```sh
make saguri
```

`build/saguri` ができます。`~/.local/bin` など、PATH の通った場所に置いてください。Chimera では `make` の代わりに `gmake` を使います。

## crawl: Web を巡回する

```sh
saguri crawl --max 2000 --scope domain https://wiki.archlinux.jp
```

| 選択肢 | 意味 | 既定 |
|---|---|---|
| `--max N` | 保存するページ数の上限 | 200 |
| `--depth N` | 開始ページからリンクをたどる深さ | 3 |
| `--scope S` | 範囲。`host`、`domain`、`any` | `host` |
| `--delay MS` | 同じホストへの接続間隔 | 1000 |
| `--jobs N` | 同時に巡回するホスト数 | 4 |
| `--allow-private` | 社内や自宅のアドレスも許可する | なし |
| `--quiet` | 失敗だけを表示する | なし |

robots.txt と `noindex`、`nofollow` に従い、1 つのホストには同時に 1 本しか接続しません。

## index: 文書を加える

```sh
saguri index ~/Documents
```

変わったファイルだけを読み直します。定期的に更新するには、cron などから実行します。

## search: 端末で検索する

```sh
saguri search -n 5 'pacman "ミラーリスト"'
```

[検索式](/search#検索式) はブラウザと同じです。シェルに解釈されないよう、全体を `'` で囲みます。

## add: HTML を 1 ページ加える

標準入力から読みます。

```sh
curl -s https://example.com/ | saguri add --url https://example.com/
```

## remove: 索引から除く

指定した文字列で始まる文書を、まとめて除きます。

```sh
saguri remove https://example.com/
```

## stats: 件数を見る

```sh
saguri stats
```

## serve: ブラウザで使う

```sh
saguri serve --port 7878
```

`http://127.0.0.1:7878/` で検索画面が開きます。

> 同じ PC の他の利用者からも見えるようになります。

## 索引の場所を変える

環境変数 `SAGURI_DIR` で指定します。

```sh
SAGURI_DIR=/mnt/data/saguri saguri index ~/Documents
```
