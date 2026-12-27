"""browser/src/c.zig の手書きの宣言を、入っている GTK / WebKitGTK のヘッダーと突き合わせる。
引数の個数と、引数・戻り値の種類 (ポインタ・4 バイト整数・8 バイト整数・浮動小数) を比べる。
使い方: python3 tests/check_externs.py"""
import os, re, shlex, subprocess, sys

here = os.path.dirname(os.path.abspath(__file__))
flags = shlex.split(subprocess.check_output(["pkg-config", "--cflags", "webkitgtk-6.0", "gio-unix-2.0"], text=True))
src = "#include <webkit/webkit.h>\n#include <gio/gunixsocketaddress.h>\n#include <glib/gstdio.h>\n#include <unistd.h>\n#include <libsoup/soup.h>\n"
text = subprocess.run([os.environ.get("CC", "cc"), "-E", "-P", "-xc", "-", *flags], input=src, capture_output=True, text=True, check=True).stdout
text = re.sub(r"^ *#.*$", "", text, flags=re.M)
text = re.sub(r"__attribute__\s*\(\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\)\)", " ", text)
text = re.sub(r"\s+", " ", text)

POINTER = {"gpointer", "gconstpointer", "GCallback", "GAsyncReadyCallback", "GDestroyNotify", "GClosureNotify", "GSourceFunc", "GThreadFunc",
           "WebKitURISchemeRequestCallback", "GStrv", "va_list"}
WIDE = {"gsize", "gssize", "gint64", "guint64", "gulong", "glong", "goffset", "GType", "GTimeSpan", "size_t", "ssize_t"}

def c_kind(t):
    t = t.strip()
    if "*" in t or "[" in t: return "P"
    words = [w for w in t.split() if w not in ("const", "extern", "volatile", "struct", "enum", "__inline")]
    if words == ["void"] or not words: return "void"
    if words[0] in POINTER: return "P"
    if words[0] in WIDE: return "8"
    if words[0] in ("gdouble", "double"): return "f64"
    if words[0] in ("gfloat", "float"): return "f32"
    return "4"  # gboolean、gint、guint、列挙型

def z_kind(t):
    t = t.strip()
    if t.startswith(("?", "*", "[")) or t in ("Ptr", "Opt", "Str", "Callback", "AsyncReady"): return "P"
    return {"void": "void", "c_int": "4", "c_uint": "4", "u32": "4", "usize": "8", "isize": "8", "i64": "8", "c_ulong": "8", "f64": "f64", "f32": "f32"}[t]

def split(args):
    out, depth, cur = [], 0, ""
    for ch in args:
        depth += (ch in "([") - (ch in ")]")
        if ch == "," and depth == 0: out.append(cur); cur = ""
        else: cur += ch
    return out + [cur] if cur.strip() else out

bad = n = 0
for m in re.finditer(r"^pub extern fn (\w+)\((.*)\) ([^()]+);$", open(f"{here}/../browser/src/c.zig").read(), re.M):
    name, args, ret = m.groups()
    n += 1
    z = [z_kind(ret)] + ["..." if x.strip() == "..." else z_kind(x.split(":", 1)[1]) for x in split(args)]
    d = re.search(r"[;}] ?([\w* ]*?[ *])\(?" + name + r"\)? ?\(((?:[^()]|\([^()]*\))*)\) ?;", text)
    if not d:
        print("ヘッダーにない:", name); bad += 1; continue
    params = [] if d[2].strip() in ("void", "") else split(d[2])
    # 引数名を取り除く (ポインタは * の有無だけで決まる)
    h = [c_kind(d[1])] + ["..." if p.strip() == "..." else c_kind(p) for p in params]
    if h != z:
        print(f"食い違い: {name}\n  ヘッダー {h}\n  c.zig    {z}"); bad += 1
print(f"{n} 個の宣言を確認、問題 {bad} 個")
sys.exit(bad > 0)
