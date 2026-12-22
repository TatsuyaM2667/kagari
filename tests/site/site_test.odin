package site_test

import "core:strings"
import "core:testing"

import site "../../site/wasm"

// site は固定領域を 1 つだけ持つので、テストは 1 本にまとめて順に呼ぶ。
@(private = "file")
call :: proc(f: proc "c" (_: i32) -> i32, s: string) -> string {
	copy(([^]u8)(site.input_ptr())[:site.input_cap()], s)
	n := f(i32(len(s)))
	return strings.clone(string(([^]u8)(site.out_ptr())[:n]), context.temp_allocator)
}

@(test)
site_works :: proc(t: ^testing.T) {
	pages: map[string]string
	defer delete(pages)
	for d in site.docs {
		html := call(site.page, d.slug)
		testing.expectf(t, strings.contains(html, "<h1>"), "%s に見出しがない", d.slug)
		testing.expectf(t, len(html) < site.OUT_CAP, "%s が出力領域に収まらない", d.slug)
		testing.expectf(t, !strings.contains(html, "**") && !strings.contains(html, "[["), "%s に読めない記法がある", d.slug)
		pages[d.slug] = html
	}
	testing.expect_value(t, call(site.page, "nothing"), "")

	// サイト内のリンクは、ページも見出しも必ずある
	links := 0
	for slug, html in pages {
		rest := html
		for {
			n := strings.index(rest, `href="`)
			if n < 0 {break}
			rest = rest[n + 6:]
			href := rest[:strings.index_byte(rest, '"')]
			if strings.has_prefix(href, "https://") {continue}
			name, _, id := strings.partition(href, "#")
			target := pages[strings.trim_prefix(name, "/") if name != "" else slug]
			links += 1
			testing.expectf(t, target != "", "%s のリンク %s の行き先がない", slug, href)
			if id != "" {
				mark := strings.concatenate({`id="`, id, `"`}, context.temp_allocator)
				testing.expectf(t, strings.contains(target, mark), "%s のリンク %s の見出しがない", slug, href)
			}
		}
	}
	testing.expect(t, links > 50)

	first :: proc(html: string) -> string {
		n := strings.index(html, `href="`)
		return "" if n < 0 else html[n + 6:][:strings.index_byte(html[n + 6:], '"')]
	}
	testing.expect_value(t, first(call(site.search, "検索式")), "/search#検索式")
	testing.expect_value(t, first(call(site.search, "ｱｾﾝﾌﾞﾗ")), "/internals#アセンブラ")
	testing.expect_value(t, first(call(site.search, "chime")), "/install#Chimera-Linux")
	testing.expect_value(t, first(call(site.search, "プライベート")), "/browser#プライベートウィンドウ")
	testing.expect(t, strings.contains(call(site.search, "allow-priv"), "<mark>private</mark>"))
	testing.expect_value(t, call(site.search, "存在しない言葉の羅列"), "")
	testing.expect_value(t, call(site.search, ""), "")
	testing.expect_value(t, call(site.search, `"" - "`), "")

	// 除外と語句
	testing.expect(t, strings.contains(call(site.search, "Zig"), "/install#"))
	testing.expect(t, !strings.contains(call(site.search, "Zig -Odin"), "/install#Chimera"))
	testing.expect(t, call(site.search, `"索引 検索 文書"`) == "")

	// 入力は HTML として解釈させない
	attack := `<img src=x onerror=alert(1)>"&`
	copy(([^]u8)(site.input_ptr())[:site.input_cap()], "img")
	site.set_query(3)
	html := call(site.demo, attack)
	testing.expect(t, strings.contains(html, "&lt;<mark>img</mark> src=x"))
	testing.expect(t, !strings.contains(html, "<img"))
	testing.expect(t, !strings.contains(call(site.search, attack), "<img"))

	// 上限いっぱいの入力でも壊れない
	call(site.demo, strings.repeat("検", 16 * 1024 / 3, context.temp_allocator))
	call(site.demo, strings.repeat("<", 16 * 1024, context.temp_allocator))
	call(site.search, strings.repeat("検索 ", 2000, context.temp_allocator))
}
