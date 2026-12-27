# 入れ方

Arch Linux と Chimera Linux 向けの手順です。どちらもソースからビルドします。

## Arch Linux

AUR の [kagari-git](https://aur.archlinux.org/packages/kagari-git) から入れます。

```sh
paru -S kagari-git
```

AUR ヘルパーを使わないときは、次のようにします。

```sh
git clone https://aur.archlinux.org/kagari-git.git
```

```sh
cd kagari-git && makepkg -si
```

日本語の文字が出ないときは、`noto-fonts-cjk` を入れてください。

## Chimera Linux

ソースを取得します。

```sh
git clone https://github.com/TatsuyaM2667/kagari.git
```

```sh
cd kagari
```

Chimera には Odin のパッケージがなく、Zig はレシピがあるだけでバイナリ配布の対象外です。`tools/toolchain.sh` が両方の公式ビルドを取得し、SHA-256 を照合して `.toolchain/` に置きます。システムには入りません。

```sh
doas apk add base-devel gmake pkgconf clang curl webkitgtk4-devel fonts-noto-sans-cjk
```

```sh
tools/toolchain.sh
```

```sh
gmake
```

```sh
doas gmake install
```

管理者権限を使わず自分だけに入れるなら、代わりに次を実行します。

```sh
gmake install PREFIX=$HOME/.local
```

## Zig と Odin の版が合わないとき

Arch でも `tools/toolchain.sh` を使えます。`.toolchain/` があれば、システムに入っている Zig と Odin より優先されます。

| 道具 | 確認済みの版 |
|---|---|
| Zig | 0.15.2、0.16.0、0.17.1 |
| Odin | dev-2026-10、dev-2026-12 |

## 取り除く

AUR から入れた場合は pacman で取り除きます。

```sh
sudo pacman -R kagari-git
```

`make install` で入れた場合は、ソースのフォルダで次を実行します。

```sh
doas gmake uninstall
```

履歴やブックマークは残ります。消すときは [データの場所](/browser#データの場所) を見てください。
