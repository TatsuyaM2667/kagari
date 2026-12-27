# 開発

## テスト

Python 3 と clang が必要です。ビルドだけなら不要です。

```sh
make test
```

次のことを確かめます。

- アセンブラと移植版の結果が一致すること
- `browser/src/c.zig` の宣言が、実際のヘッダーと一致すること
- 手元の HTTP サーバーを正しく巡回できること
- 検索と更新を同時に行っても、索引が壊れないこと

拡張機能は、本物のブラウザを隔離した環境で起動して確かめます。画面が必要です。

```sh
make test-extension
```

Firefox アカウントの同期も同じように、手元の代役サーバーを相手に確かめます。Python の cryptography が必要です。

```sh
make test-sync
```

## フォルダの構成

| 場所 | 内容 |
|---|---|
| `browser/` | ブラウザ本体（Zig） |
| `search/text/` | 文字の正規化と語の区切り（Odin） |
| `search/saguri/` | 端末用の検索エンジン saguri（Odin） |
| `search/wasm/` | saguri の検索画面の強調表示（Odin） |
| `asm/` | 高速化した処理（x86-64） |
| `site/` | このサイト |
| `packaging/arch/` | Arch の PKGBUILD |
| `tests/` | テスト |

## このサイト

文書は `site/docs/` の Markdown です。Odin で書いた `site/wasm/` に埋め込み、ページの表示も検索も WebAssembly が行います。

```sh
make site
```

`site/dist/` にできたファイルを、Cloudflare Pages に公開します。

```sh
make site-deploy
```

新しいページを加えるときは、`site/docs/` に文書を置き、`site/wasm/site.odin` の一覧に 1 行足します。
