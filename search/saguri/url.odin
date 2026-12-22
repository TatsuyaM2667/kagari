package saguri

import "core:strings"

Url :: struct {
	scheme: string, // 小文字
	host:   string, // 小文字。既定以外のポートを含む
	path:   string, // "/" で始まる
	query:  string, // "?" を含まない
}

parse_url :: proc(s: string, allocator := context.temp_allocator) -> (u: Url, ok: bool) {
	s := strings.trim_space(s)
	if i := strings.index_byte(s, '#'); i >= 0 {
		s = s[:i]
	}
	i := strings.index(s, "://")
	if i <= 0 {
		return {}, false
	}
	u.scheme = strings.to_lower(s[:i], allocator)
	if u.scheme != "http" && u.scheme != "https" {
		return {}, false
	}
	rest := s[i + 3:]
	end := strings.index_any(rest, "/?")
	auth := rest if end < 0 else rest[:end]
	rest = "" if end < 0 else rest[end:]
	if at := strings.last_index_byte(auth, '@'); at >= 0 {
		auth = auth[at + 1:] // URL に埋め込まれた認証情報は捨てる
	}
	host := strings.to_lower(auth, allocator)
	if u.scheme == "http" {
		host = strings.trim_suffix(host, ":80")
	} else {
		host = strings.trim_suffix(host, ":443")
	}
	host = strings.trim_suffix(host, ":")
	host = strings.trim_suffix(host, ".")
	if host == "" || strings.index_any(host, " <>\"'\\%") >= 0 {
		return {}, false
	}
	u.host = host
	path := rest
	if q := strings.index_byte(rest, '?'); q >= 0 {
		path = rest[:q]
		u.query = clean_query(rest[q + 1:], allocator)
	}
	u.path = escape(remove_dots(path, allocator), allocator)
	return u, true
}

url_string :: proc(u: Url, allocator := context.temp_allocator) -> string {
	if u.query != "" {
		return strings.concatenate({u.scheme, "://", u.host, u.path, "?", u.query}, allocator)
	}
	return strings.concatenate({u.scheme, "://", u.host, u.path}, allocator)
}

// 同じページを指す URL を 1 つの綴りに揃える。
canonical_url :: proc(s: string, allocator := context.temp_allocator) -> (out: string, ok: bool) {
	u := parse_url(s) or_return
	return url_string(u, allocator), true
}

resolve_url :: proc(base: Url, ref: string, allocator := context.temp_allocator) -> (Url, bool) {
	r := strings.trim_space(ref)
	if i := strings.index_byte(r, '#'); i >= 0 {
		r = r[:i]
	}
	if r == "" {
		return base, true
	}
	if strings.has_prefix(r, "//") {
		return parse_url(strings.concatenate({base.scheme, ":", r}, allocator), allocator)
	}
	if c := strings.index_any(r, ":/?"); c > 0 && r[c] == ':' {
		return parse_url(r, allocator) // mailto: や javascript: はここで落ちる
	}
	head := strings.concatenate({base.scheme, "://", base.host}, allocator)
	switch r[0] {
	case '/':
		return parse_url(strings.concatenate({head, r}, allocator), allocator)
	case '?':
		return parse_url(strings.concatenate({head, base.path, r}, allocator), allocator)
	}
	dir := base.path[:strings.last_index_byte(base.path, '/') + 1]
	return parse_url(strings.concatenate({head, dir, r}, allocator), allocator)
}

@(private = "file")
remove_dots :: proc(path: string, allocator := context.temp_allocator) -> string {
	if path == "" {
		return "/"
	}
	out := make([dynamic]string, allocator)
	parts := strings.split(path[1:], "/", allocator)
	for p, i in parts {
		last := i == len(parts) - 1
		switch p {
		case ".":
			if last {append(&out, "")}
		case "..":
			if len(out) > 0 {pop(&out)}
			if last {append(&out, "")}
		case:
			append(&out, p)
		}
	}
	return strings.concatenate({"/", strings.join(out[:], "/", allocator)}, allocator)
}

// 計測用パラメーターを外す。残りの順序は変えない。
@(private = "file")
clean_query :: proc(q: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	rest := q
	for part in strings.split_iterator(&rest, "&") {
		name := part
		if i := strings.index_byte(part, '='); i >= 0 {
			name = part[:i]
		}
		if part == "" || strings.has_prefix(name, "utm_") {
			continue
		}
		switch name {
		case "fbclid", "gclid", "yclid", "msclkid", "igshid", "mc_cid", "mc_eid":
			continue
		}
		if strings.builder_len(b) > 0 {
			strings.write_byte(&b, '&')
		}
		strings.write_string(&b, part)
	}
	return escape(strings.to_string(b), allocator)
}

HEX := "0123456789ABCDEF"

// URL にそのまま置けない文字だけを %XX にする。既にある %XX は保つ。
@(private = "file")
escape :: proc(s: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case 0 ..= ' ', 0x7F ..= 0xFF, '"', '<', '>', '\\', '^', '`', '{', '|', '}':
			strings.write_byte(&b, '%')
			strings.write_byte(&b, HEX[c >> 4])
			strings.write_byte(&b, HEX[c & 15])
		case:
			strings.write_byte(&b, c)
		}
	}
	return strings.to_string(b)
}

// クエリ値・file:// パス用。英数と一部の記号以外をすべて %XX にする。
write_component :: proc(b: ^strings.Builder, s: string, keep := "-_.~") {
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '0' ..= '9', 'a' ..= 'z', 'A' ..= 'Z':
			strings.write_byte(b, c)
		case:
			if strings.index_byte(keep, c) >= 0 {
				strings.write_byte(b, c)
			} else {
				strings.write_byte(b, '%')
				strings.write_byte(b, HEX[c >> 4])
				strings.write_byte(b, HEX[c & 15])
			}
		}
	}
}

file_url :: proc(path: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "file://")
	write_component(&b, path, "-_.~/")
	return strings.to_string(b)
}

unescape :: proc(s: string, plus_is_space := false, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '%' && i + 2 < len(s) {
			hi, lo := hex_val(s[i + 1]), hex_val(s[i + 2])
			if hi >= 0 && lo >= 0 {
				strings.write_byte(&b, u8(hi << 4 | lo))
				i += 2
				continue
			}
		}
		strings.write_byte(&b, ' ' if plus_is_space && c == '+' else c)
	}
	return strings.to_string(b)
}

hex_val :: proc(c: u8) -> int {
	switch c {
	case '0' ..= '9':
		return int(c - '0')
	case 'a' ..= 'f':
		return int(c - 'a') + 10
	case 'A' ..= 'F':
		return int(c - 'A') + 10
	}
	return -1
}

host_name :: proc(host: string) -> string {
	if strings.has_prefix(host, "[") {
		if i := strings.index_byte(host, ']'); i >= 0 {
			return host[:i + 1]
		}
	}
	if i := strings.index_byte(host, ':'); i >= 0 {
		return host[:i]
	}
	return host
}

// 登録ドメインの近似 (www.example.co.jp -> example.co.jp)。
// 公開サフィックス一覧は持たず、国別ドメインの典型的な第 2 階層だけを扱う。
site_domain :: proc(host: string) -> string {
	h := host_name(host)
	if strings.has_prefix(h, "[") || (len(h) > 0 && h[len(h) - 1] >= '0' && h[len(h) - 1] <= '9') {
		return h
	}
	last := strings.last_index_byte(h, '.')
	if last < 0 {
		return h
	}
	second := strings.last_index_byte(h[:last], '.')
	if second < 0 {
		return h
	}
	if len(h) - last - 1 == 2 {
		switch h[second + 1:last] {
		case "co", "or", "ne", "ac", "go", "gr", "ed", "lg", "ad", "com", "net", "org", "edu", "gov":
			third := strings.last_index_byte(h[:second], '.')
			return h[third + 1:]
		}
	}
	return h[second + 1:]
}
