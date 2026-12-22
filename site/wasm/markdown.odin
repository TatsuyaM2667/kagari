// サイトの文書に必要な分だけの Markdown。
//
//   # ## ###  段落 (1 行)  - 箇条書き  | 表 |  > 注意  ``` コード
//   `コード`  **強調**  [文字](行き先)  [[キー]]  {{demo}}
package site

import "core:strings"

markdown :: proc(md: string) {
	Open :: enum {None, List, Table}
	open := Open.None
	rows := 0
	shut :: proc(open: ^Open) {
		switch open^ {
		case .None:
		case .List:
			put("</ul>")
		case .Table:
			put("</tbody></table></div>")
		}
		open^ = .None
	}

	rest := md
	for line in strings.split_lines_iterator(&rest) {
		item := strings.has_prefix(line, "- ")
		row := strings.has_prefix(line, "|")
		if (open == .List && !item) || (open == .Table && !row) {shut(&open)}
		switch {
		case line == "":
		case strings.has_prefix(line, "```"):
			put(`<div class="code"><pre tabindex="0"><code>`)
			for code in strings.split_lines_iterator(&rest) {
				if code == "```" {break}
				put_text(code)
				put("\n")
			}
			put("</code></pre></div>")
		case strings.has_prefix(line, "# "):
			put("<h1>")
			inline(line[2:])
			put("</h1>")
		case strings.has_prefix(line, "## "):
			put(`<h2 id="`)
			put_id(line[3:])
			put(`">`)
			inline(line[3:])
			put(`<a class="here" href="#`)
			put_id(line[3:])
			put(`" aria-label="この見出しへのリンク">#</a></h2>`)
		case item:
			if open == .None {put("<ul>")}
			open = .List
			put("<li>")
			inline(line[2:])
			put("</li>")
		case row:
			if open == .None {
				put(`<div class="wide"><table><thead>`)
				open = .Table
				rows = 0
			}
			if rows == 1 {
				put("</thead><tbody>") // |---|---| の行
			} else {
				cells(line, "th" if rows == 0 else "td")
			}
			rows += 1
		case strings.has_prefix(line, "> "):
			put(`<p class="note">`)
			inline(line[2:])
			put("</p>")
		case line == "{{demo}}":
			put(DEMO)
		case:
			put("<p>")
			inline(line)
			put("</p>")
		}
	}
	shut(&open)
}

@(private)
DEMO :: `<form class="demo"><label for="demo-q">検索語</label><input id="demo-q" value="ブラウザ cache" autocomplete="off">` +
	`<label for="demo-s">文章</label><textarea id="demo-s" rows="2">半角のﾌﾞﾗｳｻﾞも、ぶらうざも、Cachesも見つかります。</textarea>` +
	`<div id="demo-out" aria-live="polite"></div></form>`

@(private)
cells :: proc(line, tag: string) {
	put("<tr>")
	rest := strings.trim_suffix(line[1:], "|")
	for cell in strings.split_iterator(&rest, "|") {
		put("<", tag, ">")
		inline(strings.trim_space(cell))
		put("</", tag, ">")
	}
	put("</tr>")
}

// 目次
contents :: proc(md: string) {
	put("<ul>")
	rest := md
	fence := false
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, "```") {fence = !fence}
		if fence || !strings.has_prefix(line, "## ") {continue}
		put(`<li><a href="#`)
		put_id(line[3:])
		put(`">`)
		put_text(line[3:])
		put("</a></li>")
	}
	put("</ul>")
}

@(private)
Span :: struct {
	kind:       enum {Text, Code, Strong, Key, Link},
	body, href: string,
}

// 先頭の 1 区間を読む。
@(private)
next_span :: proc(s: ^string) -> (sp: Span, ok: bool) {
	if s^ == "" {return}
	t := s^
	between :: proc(s: ^string, open, close: string) -> (string, bool) {
		if !strings.has_prefix(s^, open) {return "", false}
		n := strings.index(s[len(open):], close)
		if n < 0 {return "", false}
		body := s[len(open):][:n]
		s^ = s[len(open) + n + len(close):]
		return body, true
	}
	if b, y := between(s, "`", "`"); y {return {.Code, b, ""}, true}
	if b, y := between(s, "**", "**"); y {return {.Strong, b, ""}, true}
	if b, y := between(s, "[[", "]]"); y {return {.Key, b, ""}, true}
	if b, y := between(s, "[", "]("); y {
		if n := strings.index_byte(s^, ')'); n >= 0 {
			href := s[:n]
			s^ = s[n + 1:]
			return {.Link, b, href}, true
		}
		s^ = t
	}
	n := strings.index_any(t[1:], "`*[")
	n = len(t) if n < 0 else n + 1
	s^ = t[n:]
	return {.Text, t[:n], ""}, true
}

@(private)
inline :: proc(line: string) {
	s := line
	for sp in next_span(&s) {
		switch sp.kind {
		case .Text:
			put_text(sp.body)
		case .Code:
			put("<code>")
			put_text(sp.body)
			put("</code>")
		case .Strong:
			put("<strong>")
			put_text(sp.body)
			put("</strong>")
		case .Key:
			put("<kbd>")
			put_text(sp.body)
			put("</kbd>")
		case .Link:
			put(`<a href="`)
			put_text(sp.href)
			put(`">`)
			put_text(sp.body)
			put("</a>")
		}
	}
}

// 検索用に、記号を除いた文章だけを書き出す。
@(private)
plain :: proc(dst: []u8, line: string, code: bool) -> int {
	n := 0
	add :: proc(dst: []u8, n: ^int, s: string) {n^ += copy(dst[n^:], s)}
	if line == "" || line == "{{demo}}" || strings.has_prefix(line, "|--") {return 0}
	if code {
		add(dst, &n, line)
		add(dst, &n, " ")
		return n
	}
	s := line
	for p in ([]string{"- ", "> ", "| "}) {s = strings.trim_prefix(s, p)}
	for sp in next_span(&s) {
		if sp.kind != .Text {
			add(dst, &n, sp.body)
			continue
		}
		body := sp.body
		for len(body) > 0 {
			bar := strings.index_byte(body, '|')
			if bar < 0 {
				add(dst, &n, body)
				break
			}
			add(dst, &n, body[:bar])
			body = body[bar + 1:]
			if len(strings.trim_space(body)) > 0 || len(s) > 0 {add(dst, &n, "·")}
		}
	}
	add(dst, &n, " ")
	return n
}
