// ドキュメントサイトを動かす WebAssembly モジュール。
//
// site/docs の Markdown を埋め込み、ページの HTML、全文検索の結果、語の区切りの実演を作る。
// 語の区切りは saguri 本体と同じ search/text を使う。
// JavaScript は input_ptr に UTF-8 を書いて呼び、戻り値の長さだけ out_ptr を読む。
// メモリはすべて固定領域で、確保は行わない。
package site

import "base:runtime"
import "core:math"
import "core:strings"

import "../../search/text"

Doc :: struct {
	slug, title, md: string,
}

@(rodata)
docs := [?]Doc {
	{"install", "入れ方", #load("../docs/install.md", string)},
	{"browser", "ブラウザの使い方", #load("../docs/browser.md", string)},
	{"search", "saguri で検索する", #load("../docs/search.md", string)},
	{"cli", "saguri コマンド", #load("../docs/cli.md", string)},
	{"internals", "しくみ", #load("../docs/internals.md", string)},
	{"limits", "制限と困ったとき", #load("../docs/limits.md", string)},
	{"develop", "開発", #load("../docs/develop.md", string)},
}

INPUT_CAP :: 16 * 1024
OUT_CAP :: 512 * 1024
MAX_TERMS :: 32
MAX_UNITS :: 128
MAX_HITS :: 8
SNIPPET :: 260

@(private) input: [INPUT_CAP]u8
@(private) out: [OUT_CAP]u8
@(private) out_len: int

@(export)
input_ptr :: proc "c" () -> rawptr {return &input}

@(export)
input_cap :: proc "c" () -> i32 {return INPUT_CAP}

@(export)
out_ptr :: proc "c" () -> rawptr {return &out}

@(private)
taken :: proc(n: i32) -> string {
	return string(input[:clamp(int(n), 0, INPUT_CAP)])
}

put :: proc(parts: ..string) {
	for s in parts {out_len += copy(out[out_len:], s)}
}

// HTML に入れる文字列は、文書でも入力でも必ずここを通す。
put_text :: proc(s: string) {
	a := 0
	for i in 0 ..< len(s) {
		e: string
		switch s[i] {
		case '&':
			e = "&amp;"
		case '<':
			e = "&lt;"
		case '>':
			e = "&gt;"
		case '"':
			e = "&quot;"
		case:
			continue
		}
		put(s[a:i], e)
		a = i + 1
	}
	put(s[a:])
}

// 見出しの id。空白だけを - に替え、日本語はそのまま使う。
put_id :: proc(s: string) {
	a := 0
	for i in 0 ..< len(s) {
		if s[i] == ' ' {
			put_text(s[a:i])
			put("-")
			a = i + 1
		}
	}
	put_text(s[a:])
}

// ---------------------------------------------------------------------------
// ページ

// 入力はページ名。見つからなければ 0 を返す。
@(export)
page :: proc "c" (n: i32) -> i32 {
	context = runtime.default_context()
	out_len = 0
	slug := taken(n)
	for d, i in docs {
		if d.slug != slug {continue}
		put(`<nav class="pages" aria-label="ページ">`)
		for o in docs {
			put(`<a href="/`, o.slug, `"`)
			if o.slug == slug {put(` aria-current="page"`)}
			put(">", o.title, "</a>")
			if o.slug == slug {contents(d.md)}
		}
		put("</nav><article>")
		markdown(d.md)
		put(`<nav class="turn" aria-label="前後のページ">`)
		if i > 0 {put(`<a rel="prev" href="/`, docs[i - 1].slug, `">← `, docs[i - 1].title, "</a>")}
		if i + 1 < len(docs) {put(`<a rel="next" href="/`, docs[i + 1].slug, `">`, docs[i + 1].title, " →</a>")}
		put("</nav></article>")
		return i32(out_len)
	}
	return 0
}

// ---------------------------------------------------------------------------
// 検索

@(private)
Term :: struct {
	buf:    [text.MAX_WORD + 8]u8,
	len:    int,
	prefix: bool,
}

// 語句と除外語。正規化して本文と比べる。
@(private)
Need :: struct {
	buf:     [256]u8,
	len:     int,
	exclude: bool,
}

// 検索の単位。1 つの見出しとその本文。
@(private)
Unit :: struct {
	doc:           int,
	heading, body: string,
}

@(private) terms: [MAX_TERMS]Term
@(private) term_count: int
@(private) needs: [8]Need
@(private) need_count: int
@(private) units: [MAX_UNITS]Unit
@(private) unit_count: int
@(private) plain_buf: [256 * 1024]u8
@(private) norm_buf: [64 * 1024]u8

@(private)
need :: proc(s: string, exclude: bool) {
	if need_count == len(needs) || s == "" || len(s) * 3 > len(needs[0].buf) {return}
	x := &needs[need_count]
	x.len = text.normalize_into(x.buf[:], s)
	x.exclude = exclude
	if x.len > 0 {need_count += 1}
}

@(private)
set_terms :: proc(s: string, typing: bool) {
	term_count, need_count = 0, 0
	for i := 0; i < len(s); {
		if s[i] == ' ' {
			i += 1
			continue
		}
		neg := s[i] == '-'
		if neg {i += 1}
		stop: u8 = ' '
		if i < len(s) && s[i] == '"' {
			stop = '"'
			i += 1
		}
		a := i
		for i < len(s) && s[i] != stop {i += 1}
		part := s[a:i]
		if stop == '"' && i < len(s) {i += 1}
		if neg || stop == '"' {need(part, neg)}
		if neg {continue}

		tk := text.tokenizer_make(part)
		for tok in text.tokenizer_next(&tk) {
			if tok.kind == .Tail && tok.run_len > 1 {continue}
			if term_count == MAX_TERMS {return}
			t := &terms[term_count]
			t.len = copy(t.buf[:], tok.term)
			// 入力の途中の英単語は、続きがあるものとして探す
			t.prefix = tok.kind == .Tail || (typing && tok.kind == .Word && a + tok.end == len(s) && t.len > 1)
			term_count += 1
		}
	}
}

// 一致した検索語の番号と、光らせる範囲の終わり。
@(private)
matching :: proc(tok: text.Token, source: string) -> (term, end: int) {
	for &t, i in terms[:term_count] {
		s := string(t.buf[:t.len])
		if !t.prefix {
			if tok.term == s {return i, tok.end}
		} else if strings.has_prefix(tok.term, s) {
			if tok.kind != .Bigram {return i, tok.end}
			it := text.Norm_Iter{s = source, pos = tok.start}
			_, _, first, _ := text.norm_next(&it)
			return i, first
		}
	}
	return -1, 0
}

// 検索語に一致した部分を <mark> で囲んで書く。
@(private)
put_marked :: proc(s: string) {
	from, to, done := 0, 0, 0
	tk := text.tokenizer_make(s)
	for tok in text.tokenizer_next(&tk) {
		i, end := matching(tok, s)
		if i < 0 {continue}
		if tok.start > to || to == 0 {
			if to > from {
				put_text(s[done:from])
				put("<mark>")
				put_text(s[from:to])
				put("</mark>")
				done = to
			}
			from = tok.start
		}
		to = max(to, end)
	}
	if to > from {
		put_text(s[done:from])
		put("<mark>")
		put_text(s[from:to])
		put("</mark>")
		done = to
	}
	put_text(s[done:])
}

@(private)
prepare_units :: proc() {
	if unit_count > 0 {return}
	used := 0
	for d, di in docs {
		rest := d.md
		heading := ""
		body := used
		fence := false
		for line in strings.split_lines_iterator(&rest) {
			if strings.has_prefix(line, "```") {
				fence = !fence
				continue
			}
			if !fence && strings.has_prefix(line, "# ") {continue}
			if !fence && strings.has_prefix(line, "## ") {
				units[unit_count] = {di, heading, string(plain_buf[body:used])}
				unit_count += 1
				heading = line[3:]
				body = used
				continue
			}
			used += plain(plain_buf[used:], line, fence)
		}
		units[unit_count] = {di, heading, string(plain_buf[body:used])}
		unit_count += 1
	}
}

@(private)
Hit :: struct {
	unit:  int,
	score: f32,
}

// 順位の決め方は saguri と同じ考え方で、見出し 1 つを 1 文書とみなす。
@(export)
search :: proc "c" (n: i32) -> i32 {
	context = runtime.default_context()
	out_len = 0
	prepare_units()
	set_terms(taken(n), true)
	if term_count == 0 {return 0}

	@(static) tf: [MAX_UNITS][MAX_TERMS]f32
	length: [MAX_UNITS]f32
	df: [MAX_TERMS]f32
	total: f32
	for u, ui in units[:unit_count] {
		tf[ui] = {}
		sources := [3]string{docs[u.doc].title, u.heading, u.body}
		weights := [3]f32{2, 4, 1}
		for s, k in sources {
			tk := text.tokenizer_make(s)
			for tok in text.tokenizer_next(&tk) {
				length[ui] += weights[k]
				if i, _ := matching(tok, s); i >= 0 {tf[ui][i] += weights[k]}
			}
		}
		for i in 0 ..< term_count {if tf[ui][i] > 0 {df[i] += 1}}
		total += length[ui]
	}
	average := total / f32(unit_count)

	hits: [MAX_HITS]Hit
	count := 0
	next: for u, ui in units[:unit_count] {
		score, cover, whole: f32
		for i in 0 ..< term_count {
			idf := math.ln(1 + (f32(unit_count) - df[i] + 0.5) / (df[i] + 0.5))
			whole += idf
			if tf[ui][i] == 0 {continue}
			cover += idf
			score += idf * tf[ui][i] * 2.2 / (tf[ui][i] + 1.2 * (0.4 + 0.6 * length[ui] / average))
		}
		if score == 0 || cover < 0.55 * whole {continue}
		if need_count > 0 {
			body := norm_buf[:text.normalize_into(norm_buf[:], u.body)]
			head_buf: [512]u8
			head := head_buf[:text.normalize_into(head_buf[:], u.heading)]
			for &x in needs[:need_count] {
				s := string(x.buf[:x.len])
				found := strings.contains(string(body), s) || strings.contains(string(head), s)
				if found == x.exclude {continue next}
			}
		}
		score *= (cover / whole) * (cover / whole)
		at := count
		for at > 0 && hits[at - 1].score < score {at -= 1}
		if at == MAX_HITS {continue}
		count = min(count + 1, MAX_HITS)
		for k := count - 1; k > at; k -= 1 {hits[k] = hits[k - 1]}
		hits[at] = {ui, score}
	}

	for h in hits[:count] {
		u := &units[h.unit]
		d := &docs[u.doc]
		put(`<li><a href="/`, d.slug)
		if u.heading != "" {
			put("#")
			put_id(u.heading)
		}
		put(`"><b>`)
		put_marked(u.heading if u.heading != "" else d.title)
		put("</b>")
		if u.heading != "" {
			put("<i>")
			put_text(d.title)
			put("</i>")
		}
		put("<span>")
		snippet(u.body)
		put("</span></a></li>")
	}
	return i32(out_len)
}

// 一致がいちばん多く集まるところを抜き出す。
@(private)
snippet :: proc(s: string) {
	Spot :: struct {at, term: int}
	@(static) spots: [512]Spot
	count := 0
	tk := text.tokenizer_make(s)
	for tok in text.tokenizer_next(&tk) {
		if i, _ := matching(tok, s); i >= 0 && count < len(spots) {
			spots[count] = {tok.start, i}
			count += 1
		}
	}
	best, best_score := 0, 0
	for a, k in spots[:count] {
		seen: bit_set[0 ..< MAX_TERMS]
		same := 0
		for b in spots[k:count] {
			if b.at > a.at + SNIPPET - 60 {break}
			seen += {b.term}
			same += 1
		}
		if score := card(seen) * 100 + same; score > best_score {best, best_score = a.at, score}
	}
	from := best - 40 if best > 60 else 0
	for from > 0 && s[from] & 0xC0 == 0x80 {from -= 1}
	to := min(from + SNIPPET, len(s))
	for to < len(s) && s[to] & 0xC0 == 0x80 {to += 1}
	if from > 0 {put("…")}
	put_marked(strings.trim_space(s[from:to]))
	if to < len(s) {put("…")}
}

// ---------------------------------------------------------------------------
// 語の区切りの実演

@(export)
set_query :: proc "c" (n: i32) {
	context = runtime.default_context()
	set_terms(taken(n), false)
}

@(export)
demo :: proc "c" (n: i32) -> i32 {
	context = runtime.default_context()
	out_len = 0
	s := taken(n)
	put(`<p class="read">`)
	put_marked(s)
	put(`</p><ul class="cuts">`)
	tk := text.tokenizer_make(s)
	for tok in text.tokenizer_next(&tk) {
		// 並びの最後の 1 文字は前方一致のためだけの印なので、単独の文字のときだけ見せる
		if tok.kind == .Tail && tok.run_len > 1 {continue}
		if out_len > OUT_CAP - 4096 {break}
		i, _ := matching(tok, s)
		put(`<li class="on">` if i >= 0 else "<li>")
		put_text(tok.term)
		put("</li>")
	}
	put("</ul>")
	return i32(out_len)
}
