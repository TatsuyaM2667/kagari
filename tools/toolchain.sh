#!/bin/sh
# 決まった版の Zig と Odin を .toolchain/ に取得する。
#
# どちらも静的リンクの実行ファイルなので、glibc の Arch でも musl の Chimera でもそのまま動く。
# システムには何も入れない。取得したものは SHA-256 を照合してから展開する。
set -eu
cd "$(dirname "$0")/.."

case $(uname -m) in
x86_64)
    zig_url=https://files.pythonhosted.org/packages/db/81/f9f5c7fd68d80b8edff2a641a1c95ac4125356387d298374227040b8e1e8/ziglang-0.15.2-py3-none-manylinux_2_12_x86_64.manylinux2010_x86_64.musllinux_1_1_x86_64.whl
    zig_sum=806316453d1ede7174ed3fefb8e5348154629089c3bb5fe812dfd0e172fac130
    odin_file=odin-linux-amd64-dev-2026-12.tar.gz
    odin_sum=ba6a84b22abf05827792352b859a573ddca5c25c7fd1743ca9194609b11fec01
    ;;
aarch64)
    zig_url=https://files.pythonhosted.org/packages/53/7d/8c277208250ffa72f12a10f52dfc1d45850f08244093065b40c5f4628260/ziglang-0.15.2-py3-none-manylinux_2_17_aarch64.manylinux2014_aarch64.musllinux_1_1_aarch64.whl
    zig_sum=edc0aa60ec964a4cf462d40f68d7de242ddf37fd9a80f2afaee6397059463230
    odin_file=odin-linux-arm64-dev-2026-12.tar.gz
    odin_sum=5355be842234b095c9ba3389f41f269aa8f207046b0027de263fec18f106d935
    ;;
*)
    echo "この CPU ($(uname -m)) 用の Zig と Odin は用意していません" >&2
    exit 1
    ;;
esac

dir=.toolchain
mkdir -p "$dir"

fetch() { # URL ハッシュ 保存先
    if [ ! -f "$3" ] || ! echo "$2  $3" | sha256sum -c - >/dev/null 2>&1; then
        echo "取得: ${1##*/}"
        curl -fL --proto '=https' -o "$3.part" "$1"
        echo "$2  $3.part" | sha256sum -c - >/dev/null || {
            echo "ハッシュが一致しません: $3" >&2
            rm -f "$3.part"
            exit 1
        }
        mv "$3.part" "$3"
    fi
}

fetch "$zig_url" "$zig_sum" "$dir/zig.whl"
fetch "https://github.com/odin-lang/Odin/releases/download/dev-2026-12/$odin_file" "$odin_sum" "$dir/odin.tar.gz"

rm -rf "$dir/zig" "$dir/odin"
mkdir "$dir/zig" "$dir/odin"
# Python の wheel は zip。bsdtar (Arch では libarchive、Chimera では標準の tar) で展開できる
if command -v bsdtar >/dev/null; then
    bsdtar -xf "$dir/zig.whl" -C "$dir/zig"
elif command -v unzip >/dev/null; then
    unzip -q "$dir/zig.whl" -d "$dir/zig"
else
    tar -xf "$dir/zig.whl" -C "$dir/zig"
fi
chmod +x "$dir/zig/ziglang/zig"
tar -xzf "$dir/odin.tar.gz" -C "$dir/odin"

printf '#!/bin/sh\nexec "%s/zig/ziglang/zig" "$@"\n' "$PWD/$dir" >"$dir/zig.sh"
odin=$(find "$dir/odin" -type f -name odin | head -n 1)
printf '#!/bin/sh\nexec "%s/%s" "$@"\n' "$PWD" "$odin" >"$dir/odin.sh"
chmod +x "$dir/zig.sh" "$dir/odin.sh"
echo "Zig  $("$dir/zig.sh" version)"
echo "Odin $("$dir/odin.sh" version | sed 's/.*version //')"
