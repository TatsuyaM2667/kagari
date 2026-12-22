package saguri_test

import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import sg "../../search/saguri"

@(private = "file")
temp_index :: proc(name: string) -> string {
	dir := fmt.aprintf("%s/saguri-test-%s-%d", os.get_env("TMPDIR", context.temp_allocator) if os.get_env("TMPDIR", context.temp_allocator) != "" else "/tmp", name, os.get_pid(), allocator = context.temp_allocator)
	os.remove_all(dir)
	os.make_directory_all(dir)
	return dir
}

@(private = "file")
urls_of :: proc(ix: ^sg.Index, query: string) -> string {
	res := sg.search(ix, sg.parse_query(query), 0, 20)
	out := make([dynamic]string, context.temp_allocator)
	for h in res.hits {
		d := sg.doc_get(&ix.segs[h.ref.seg], int(h.ref.doc))
		append(&out, d.url[strings.last_index_byte(d.url, '/') + 1:])
	}
	return strings.join(out[:], " ", context.temp_allocator)
}

@(test)
asm_lower_matches_reference :: proc(t: ^testing.T) {
	src: [300]u8
	for &b, i in src {b = u8(i)}
	for n in 0 ..< 270 {
		for shift in 0 ..< 17 {
			a, b: [320]u8
			slice.fill(a[:], 0xAA)
			slice.fill(b[:], 0xAA)
			sg.ascii_lower(a[shift:], string(src[shift:shift + n]))
			sg.ascii_lower_ref(b[shift:], string(src[shift:shift + n]))
			testing.expect(t, a == b, "範囲外への書き込みか、値の違い")
		}
	}
}

@(test)
asm_find_matches_reference :: proc(t: ^testing.T) {
	// 文字の種類を少なくして、部分一致の候補が多い厳しい条件にする
	for _ in 0 ..< 200_000 {
		hay: [90]u8
		n := rand.int_max(90)
		for &c in hay[:n] {c = 'a' + u8(rand.int_max(2))}
		m := rand.int_max(24)
		needle: [24]u8
		for &c in needle[:m] {c = 'a' + u8(rand.int_max(2))}
		if rand.int_max(2) == 0 && n > m {
			at := rand.int_max(n - m + 1)
			copy(needle[:m], hay[at:])
		}
		h, k := string(hay[:n]), string(needle[:m])
		if sg.find(h, k) != sg.find_ref(h, k) {
			testing.expectf(t, false, "find(%q, %q) = %d, 正解 %d", h, k, sg.find(h, k), sg.find_ref(h, k))
			return
		}
	}
}

@(test)
asm_bm25_matches_reference :: proc(t: ^testing.T) {
	N :: 500
	norms: [N]f32
	for &x in norms {x = rand.float32_range(0.3, 5)}
	for n in 0 ..< 60 {
		ids: [N]u32
		for &x, i in ids {x = u32(i)}
		rand.shuffle(ids[:])
		tfs: [N]u32
		for &x in tfs {x = u32(rand.int_max(1000)) + 1}
		a, ac, b, bc: [N]f32
		sg.bm25_accumulate(a[:], ac[:], ids[:n], tfs[:n], norms[:], 2.5, 2.2)
		sg.bm25_ref(b[:], bc[:], ids[:n], tfs[:n], norms[:], 2.5, 2.2)
		for i in 0 ..< N {
			testing.expect(t, abs(a[i] - b[i]) < 1e-5 && ac[i] == bc[i])
		}
	}
}

@(test)
urls :: proc(t: ^testing.T) {
	canon :: proc(s: string) -> string {
		u, ok := sg.canonical_url(s)
		return u if ok else "-"
	}
	testing.expect_value(t, canon("HTTPS://User:pw@Example.COM:443/a/../b/./c#x"), "https://example.com/b/c")
	testing.expect_value(t, canon("http://example.com"), "http://example.com/")
	testing.expect_value(t, canon("http://example.com?utm_source=x&a=1&fbclid=2"), "http://example.com/?a=1")
	testing.expect_value(t, canon("https://ja.example/日本 語"), "https://ja.example/%E6%97%A5%E6%9C%AC%20%E8%AA%9E")
	testing.expect_value(t, canon("javascript:alert(1)"), "-")
	testing.expect_value(t, canon("http://a\"b/"), "-")
	base, _ := sg.parse_url("https://e.com/a/b?q=1")
	for c in ([][2]string {
			{"c", "https://e.com/a/c"},
			{"../c", "https://e.com/c"},
			{"/c?x=1", "https://e.com/c?x=1"},
			{"?z", "https://e.com/a/b?z"},
			{"//f.com/x", "https://f.com/x"},
			{"c:d", "-"},
			{"mailto:a@b.c", "-"},
			{"../../../x", "https://e.com/x"},
		}) {
		u, ok := sg.resolve_url(base, c[0])
		testing.expect_value(t, sg.url_string(u) if ok else "-", c[1])
	}
	testing.expect_value(t, sg.site_domain("www.docs.example.co.jp:8080"), "example.co.jp")
	testing.expect_value(t, sg.site_domain("a.b.example.com"), "example.com")
}

@(test)
private_addresses :: proc(t: ^testing.T) {
	for h in ([]string{"localhost", "127.0.0.1", "10.1.2.3", "192.168.0.1", "172.20.1.1", "169.254.169.254", "2130706433", "0x7f.1", "[::1]", "nas.local", "0177.0.0.1"}) {
		testing.expectf(t, sg.is_local_name(h), "%s を通してしまう", h)
	}
	for h in ([]string{"example.com", "8.8.8.8", "face.cafe", "1.1.1.1.example"}) {
		testing.expectf(t, !sg.is_local_name(h), "%s を止めてしまう", h)
	}
	v6: [16]u8
	v6[15] = 1
	testing.expect(t, sg.is_private_v6(v6))
	v6 = {10 = 0xFF, 11 = 0xFF, 12 = 192, 13 = 168, 14 = 1, 15 = 1}
	testing.expect(t, sg.is_private_v6(v6))
	v6 = {0 = 0x26, 1 = 0x06, 15 = 9}
	testing.expect(t, !sg.is_private_v6(v6))
}

@(test)
robots :: proc(t: ^testing.T) {
	r := sg.parse_robots("User-agent: other\nDisallow: /\n\nUser-agent: *\nDisallow: /private\nAllow: /private/ok\nDisallow: /*.php$\nCrawl-delay: 2\n", context.temp_allocator)
	testing.expect_value(t, r.delay, 2)
	testing.expect(t, sg.robots_allows(r, "/"))
	testing.expect(t, !sg.robots_allows(r, "/private/x"))
	testing.expect(t, sg.robots_allows(r, "/private/ok/1"))
	testing.expect(t, !sg.robots_allows(r, "/a/b.php"))
	testing.expect(t, sg.robots_allows(r, "/a/b.php5"))
	r = sg.parse_robots("User-agent: *\nDisallow:\nUser-agent: Saguri\nDisallow: /", context.temp_allocator)
	testing.expect(t, !sg.robots_allows(r, "/x"))
}

@(test)
html_extraction :: proc(t: ^testing.T) {
	p := sg.parse_html(`<!doctype html><title>題名 &amp; <b>x</title><meta name=description content="説明">
<style>p{}</style><script>if (a<b) "</p>"</script><h1 title="a>b">見出し</h1><p>1 &lt; 2 a < b<br>次&#x3042;
<a href='/x?a=1&amp;b=2'>link</a><a rel=nofollow href=/no>n</a><!-- <a href=/c> --><img alt="絵">`)
	testing.expect_value(t, p.title, "題名 & x")
	testing.expect_value(t, p.description, "説明")
	testing.expect_value(t, p.text, "見出し\n1 < 2 a < b\n次あ linkn 絵")
	testing.expect_value(t, len(p.links), 1)
	testing.expect_value(t, p.links[0], "/x?a=1&b=2")
	// 途中で切れた入力でも止まらない
	full := `<a href="x" b='y'><!-- c --><script>z</script>&#x41;&bogus;</p>`
	for i in 0 ..= len(full) {sg.parse_html(full[:i])}
}

@(test)
charsets :: proc(t: ^testing.T) {
	sjis := [?]u8{0x93, 0xFA, 0x96, 0x7B, 0x8C, 0xEA, 0x82, 0xCC, 0x83, 0x65, 0x83, 0x58, 0x83, 0x67} // 日本語のテスト
	euc := [?]u8{0xC6, 0xFC, 0xCB, 0xDC, 0xB8, 0xEC, 0xA4, 0xCE, 0xA5, 0xC6, 0xA5, 0xB9, 0xA5, 0xC8}
	testing.expect_value(t, sg.to_utf8(sjis[:], "Shift_JIS"), "日本語のテスト")
	testing.expect_value(t, sg.to_utf8(sjis[:], ""), "日本語のテスト")
	testing.expect_value(t, sg.to_utf8(euc[:], "euc-jp"), "日本語のテスト")
	testing.expect_value(t, sg.to_utf8(euc[:], ""), "日本語のテスト")
}

@(test)
ranking_and_filters :: proc(t: ^testing.T) {
	dir := temp_index("rank")
	defer os.remove_all(dir)
	w := sg.writer_make(dir)
	add :: proc(w: ^sg.Writer, url, title, text: string, kind := sg.Doc_Kind.Web) {
		sg.writer_add(w, sg.Doc{url = url, title = title, text = text, kind = kind})
	}
	add(&w, "https://a.example/cat", "猫の飼い方", "猫は静かな場所を好みます。")
	add(&w, "https://a.example/dog", "犬の飼い方", "犬は散歩が必要です。となりの猫とも仲良し。")
	add(&w, "https://b.example/engine", "検索エンジンの仕組み", "転置索引とランキングで検索エンジンを作る。")
	add(&w, "https://b.example/car", "自動車", "エンジンを検索して修理する。")
	add(&w, "file:///home/u/memo.md", "メモ", "Ｚｉｇ と Odin で検索エンジンを書く", .Local)
	testing.expect_value(t, sg.writer_commit(&w), nil)
	ix := sg.index_open(dir)
	defer sg.index_close(ix)

	testing.expect_value(t, urls_of(ix, "猫"), "cat dog")
	testing.expect_value(t, urls_of(ix, "ネコ"), "")
	r := urls_of(ix, "検索エンジン")
	testing.expectf(t, strings.has_prefix(r, "engine"), "題名の一致が先頭に来ない: %s", r)
	testing.expect_value(t, urls_of(ix, `"検索エンジン" type:local`), "memo.md")
	testing.expect_value(t, urls_of(ix, "zig"), "memo.md")
	testing.expect_value(t, urls_of(ix, "えんじん site:b.example -修理"), "engine")
	testing.expect_value(t, urls_of(ix, "存在しない語彙"), "")
	testing.expect_value(t, len(sg.suggest(ix, "飼い方", 5)), 2)
}

@(test)
updates_merges_and_deletes :: proc(t: ^testing.T) {
	dir := temp_index("merge")
	defer os.remove_all(dir)
	for round in 0 ..< 23 {
		w := sg.writer_make(dir)
		for i in 0 ..< 10 {
			sg.writer_add(&w, sg.Doc {
				url   = fmt.tprintf("https://x.example/%d", i),
				title = fmt.tprintf("page%d", i),
				text  = fmt.tprintf("common round%dx", round),
			})
		}
		sg.writer_add(&w, sg.Doc{url = fmt.tprintf("https://x.example/only%d", round), title = "single", text = "single"})
		if round == 20 {
			sg.writer_add(&w, sg.Doc{url = "https://x.example/3", kind = .Deleted})
		}
		if round > 20 {
			sg.writer_add(&w, sg.Doc{url = "https://x.example/3", kind = .Deleted})
		}
		testing.expect_value(t, sg.writer_commit(&w), nil)
	}
	ix := sg.index_open(dir)
	defer sg.index_close(ix)
	testing.expect_value(t, ix.web, 9 + 23)
	testing.expectf(t, len(ix.segs) < 8, "セグメントが統合されていない: %d", len(ix.segs))
	testing.expect_value(t, sg.search(ix, sg.parse_query("round22x"), 0, 50).total, 9)
	testing.expect_value(t, sg.search(ix, sg.parse_query("round5x"), 0, 50).total, 0)
	testing.expect_value(t, sg.search(ix, sg.parse_query("single"), 0, 50).total, 23)
	// 使われていないセグメントが残っていない
	files, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	n := 0
	for f in files {n += int(strings.has_suffix(f.name, ".sgr"))}
	testing.expect_value(t, n, len(ix.segs))
}

@(test)
truncated_segment_is_rejected :: proc(t: ^testing.T) {
	dir := temp_index("broken")
	defer os.remove_all(dir)
	w := sg.writer_make(dir)
	sg.writer_add(&w, sg.Doc{url = "https://x.example/", title = "a", text = "b"})
	sg.writer_commit(&w)
	names := sg.manifest_read(dir, context.temp_allocator)
	path := fmt.tprintf("%s/%s", dir, names[0])
	data, _ := os.read_entire_file(path, context.temp_allocator)
	for n in ([]int{0, 10, 80, len(data) - 1}) {
		_ = os.write_entire_file(path, data[:n])
		_, ok := sg.segment_open(dir, names[0])
		testing.expect(t, !ok)
	}
}
