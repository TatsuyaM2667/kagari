package saguri

import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

Page :: struct {
	title:       string,
	description: string,
	text:        string,
	base:        string,
	canonical:   string,
	links:       [dynamic]string, // href の生の値 (実体参照は展開済み)
	noindex:     bool,
	nofollow:    bool,
}

MAX_TEXT :: 200 * 1024 // 1 文書あたり保存する本文の上限

@(private = "file")
Attr_Iter :: struct {
	s:   string,
	pos: int,
}

@(private = "file")
is_space :: proc(c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f'
}

@(private = "file")
attr_next :: proc(it: ^Attr_Iter) -> (name, value: string, ok: bool) {
	s := it.s
	for it.pos < len(s) && (is_space(s[it.pos]) || s[it.pos] == '/') {
		it.pos += 1
	}
	if it.pos >= len(s) {
		return "", "", false
	}
	a := it.pos
	it.pos += 1 // 先頭が '=' でも必ず進む
	for it.pos < len(s) && !is_space(s[it.pos]) && s[it.pos] != '=' && s[it.pos] != '/' {
		it.pos += 1
	}
	name = strings.to_lower(s[a:it.pos], context.temp_allocator)
	for it.pos < len(s) && is_space(s[it.pos]) {
		it.pos += 1
	}
	if it.pos >= len(s) || s[it.pos] != '=' {
		return name, "", true
	}
	it.pos += 1
	for it.pos < len(s) && is_space(s[it.pos]) {
		it.pos += 1
	}
	if it.pos >= len(s) {
		return name, "", true
	}
	if q := s[it.pos]; q == '"' || q == '\'' {
		it.pos += 1
		a = it.pos
		for it.pos < len(s) && s[it.pos] != q {
			it.pos += 1
		}
		value = s[a:it.pos]
		it.pos = min(it.pos + 1, len(s))
	} else {
		a = it.pos
		for it.pos < len(s) && !is_space(s[it.pos]) {
			it.pos += 1
		}
		value = s[a:it.pos]
	}
	return name, decode_entities(value), true
}

// '<' の次から始まるタグの終わり ('>' の位置)。引用符の中の '>' は無視する。
@(private = "file")
tag_end :: proc(s: string, from: int) -> int {
	quote: u8
	after_eq := false
	for i in from ..< len(s) {
		c := s[i]
		if quote != 0 {
			if c == quote {quote = 0}
			continue
		}
		if c == '>' {
			return i
		}
		if (c == '"' || c == '\'') && after_eq {
			quote = c
		}
		if !is_space(c) {
			after_eq = c == '='
		}
	}
	return -1
}

@(private = "file")
is_block :: proc(tag: string) -> bool {
	switch tag {
	case "p", "div", "br", "li", "ul", "ol", "dl", "dt", "dd", "tr", "td", "th", "table", "h1", "h2", "h3",
	     "h4", "h5", "h6", "section", "article", "header", "footer", "main", "nav", "aside", "pre",
	     "blockquote", "hr", "form", "figure", "figcaption", "option", "title", "body", "details", "summary":
		return true
	}
	return false
}

// 中身を読み飛ばす要素。終了タグだけを探す。
@(private = "file")
is_skipped :: proc(tag: string) -> bool {
	switch tag {
	case "script", "style", "template", "svg", "math", "iframe", "textarea", "noframes", "object", "select":
		return true
	}
	return false
}

@(private = "file")
Text_Out :: struct {
	b:     strings.Builder,
	space: bool, // 次の文字の前に空白が要る
	brk:   bool, // 次の文字の前に改行が要る
}

@(private = "file")
put_text :: proc(o: ^Text_Out, raw: string) {
	s := decode_entities(raw)
	for i := 0; i < len(s); {
		if is_space(s[i]) {
			o.space = true
			i += 1
			continue
		}
		a := i
		for i < len(s) && !is_space(s[i]) {
			i += 1
		}
		if strings.builder_len(o.b) > 0 {
			if o.brk {
				strings.write_byte(&o.b, '\n')
			} else if o.space {
				strings.write_byte(&o.b, ' ')
			}
		}
		o.brk, o.space = false, false
		strings.write_string(&o.b, s[a:i])
	}
}

parse_html :: proc(s: string) -> (page: Page) {
	page.links = make([dynamic]string, context.temp_allocator)
	body := Text_Out{b = strings.builder_make(context.temp_allocator)}
	title := Text_Out{b = strings.builder_make(context.temp_allocator)}
	in_title := false
	i := 0
	for i < len(s) {
		lt := strings.index_byte(s[i:], '<')
		if lt < 0 {
			put_text(&title if in_title else &body, s[i:])
			break
		}
		if lt > 0 {
			put_text(&title if in_title else &body, s[i:i + lt])
			i += lt
		}
		if strings.has_prefix(s[i:], "<!--") {
			e := strings.index(s[i + 4:], "-->")
			i = len(s) if e < 0 else i + 4 + e + 3
			continue
		}
		if i + 1 >= len(s) {
			break
		}
		c := s[i + 1]
		closing := c == '/'
		name_at := i + 2 if closing else i + 1
		is_name := name_at < len(s) && ((s[name_at] | 32) >= 'a' && (s[name_at] | 32) <= 'z')
		if !is_name {
			if c == '!' || c == '?' || closing {
				e := strings.index_byte(s[i:], '>')
				i = len(s) if e < 0 else i + e + 1
			} else {
				put_text(&title if in_title else &body, "<") // 「a < b」のような地の文
				i += 1
			}
			continue
		}
		e := tag_end(s, name_at)
		if e < 0 {
			break
		}
		n := name_at
		for n < e && !is_space(s[n]) && s[n] != '/' {
			n += 1
		}
		tag := strings.to_lower(s[name_at:n], context.temp_allocator)
		attrs := Attr_Iter{s = s[n:e]}
		i = e + 1

		if is_block(tag) {
			body.brk = true
		}
		if closing {
			if tag == "title" {in_title = false}
			continue
		}
		if is_skipped(tag) {
			if s[e - 1] != '/' {
				i = skip_element(s, i, tag)
			}
			body.space = true
			continue
		}
		switch tag {
		case "title":
			in_title = strings.builder_len(title.b) == 0
		case "a", "area":
			href, rel: string
			for name, value in attr_next(&attrs) {
				if name == "href" {href = value}
				if name == "rel" {rel = strings.to_lower(value, context.temp_allocator)}
			}
			if href != "" && !strings.contains(rel, "nofollow") {
				append(&page.links, href)
			}
		case "frame":
			for name, value in attr_next(&attrs) {
				if name == "src" {append(&page.links, value)}
			}
		case "base":
			for name, value in attr_next(&attrs) {
				if name == "href" && page.base == "" {page.base = value}
			}
		case "link":
			href, rel: string
			for name, value in attr_next(&attrs) {
				if name == "href" {href = value}
				if name == "rel" {rel = strings.to_lower(value, context.temp_allocator)}
			}
			if rel == "canonical" {page.canonical = href}
		case "img":
			for name, value in attr_next(&attrs) {
				if name == "alt" && value != "" {
					body.space = true
					put_text(&body, value)
					body.space = true
				}
			}
		case "meta":
			name, content: string
			for k, v in attr_next(&attrs) {
				if k == "name" {name = strings.to_lower(v, context.temp_allocator)}
				if k == "content" {content = v}
			}
			switch name {
			case "description":
				page.description = strings.trim_space(content)
			case "robots", "saguri":
				v := strings.to_lower(content, context.temp_allocator)
				page.noindex |= strings.contains(v, "noindex") || strings.contains(v, "none")
				page.nofollow |= strings.contains(v, "nofollow") || strings.contains(v, "none")
			}
		}
	}
	page.title = clip(strings.to_string(title.b), 300)
	page.text = clip(strings.to_string(body.b), MAX_TEXT)
	return
}

@(private = "file")
skip_element :: proc(s: string, from: int, tag: string) -> int {
	i := from
	for {
		p := strings.index(s[i:], "</")
		if p < 0 {
			return len(s)
		}
		i += p + 2
		if len(s) - i >= len(tag) && strings.equal_fold(s[i:i + len(tag)], tag) {
			e := strings.index_byte(s[i:], '>')
			return len(s) if e < 0 else i + e + 1
		}
	}
}

// 文字の途中で切らずに n バイト以下へ縮める。
clip :: proc(s: string, n: int) -> string {
	if len(s) <= n {
		return s
	}
	e := n
	for e > 0 && (s[e] & 0xC0) == 0x80 {
		e -= 1
	}
	return s[:e]
}

// meta 要素で申告された文字コード。先頭 2KB だけを見る。
sniff_charset :: proc(data: []u8) -> string {
	head := strings.to_lower(string(data[:min(len(data), 2048)]), context.temp_allocator)
	i := strings.index(head, "charset=")
	if i < 0 {
		return ""
	}
	v := strings.trim_left(head[i + 8:], " \"'")
	e := strings.index_any(v, " \"'>;/\r\n")
	return v if e < 0 else v[:e]
}

decode_entities :: proc(s: string) -> string {
	if strings.index_byte(s, '&') < 0 {
		return s
	}
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(s); {
		if s[i] != '&' {
			strings.write_byte(&b, s[i])
			i += 1
			continue
		}
		semi := strings.index_byte(s[i:min(len(s), i + 12)], ';')
		if semi > 1 {
			if r, ok := entity(s[i + 1:i + semi]); ok {
				strings.write_rune(&b, r)
				i += semi + 1
				continue
			}
		}
		strings.write_byte(&b, '&')
		i += 1
	}
	return strings.to_string(b)
}

@(private = "file")
entity :: proc(name: string) -> (r: rune, ok: bool) {
	if name[0] == '#' {
		v: u64
		if len(name) > 2 && (name[1] == 'x' || name[1] == 'X') {
			v, ok = strconv.parse_u64_of_base(name[2:], 16)
		} else {
			v, ok = strconv.parse_u64_of_base(name[1:], 10)
		}
		if !ok || v == 0 || v > 0x10FFFF || (v >= 0xD800 && v < 0xE000) {
			return utf8.RUNE_ERROR, ok
		}
		return rune(v), true
	}
	switch name {
	case "amp": return '&', true
	case "lt": return '<', true
	case "gt": return '>', true
	case "quot": return '"', true
	case "apos": return '\'', true
	case "nbsp", "ensp", "emsp", "thinsp": return ' ', true
	case "copy": return '©', true
	case "reg": return '®', true
	case "trade": return '™', true
	case "hellip": return '…', true
	case "mdash": return '—', true
	case "ndash": return '–', true
	case "lsquo": return '‘', true
	case "rsquo": return '’', true
	case "ldquo": return '“', true
	case "rdquo": return '”', true
	case "laquo": return '«', true
	case "raquo": return '»', true
	case "middot": return '·', true
	case "bull": return '•', true
	case "times": return '×', true
	case "yen": return '¥', true
	case "rarr": return '→', true
	case "larr": return '←', true
	case "eacute": return 'é', true
	case "egrave": return 'è', true
	case "agrave": return 'à', true
	case "uuml": return 'ü', true
	case "ouml": return 'ö', true
	case "auml": return 'ä', true
	case "szlig": return 'ß', true
	}
	return 0, false
}
