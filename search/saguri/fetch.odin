package saguri

import "base:runtime"
import "core:c"
import "core:os"
import "core:strings"

// libcurl の最小限の束縛。TLS と HTTP/2 は libcurl に任せる。
CURL :: distinct rawptr

@(default_calling_convention = "c")
foreign _ {
	curl_global_init :: proc(flags: c.long) -> c.int ---
	curl_easy_init :: proc() -> CURL ---
	curl_easy_cleanup :: proc(h: CURL) ---
	curl_easy_reset :: proc(h: CURL) ---
	curl_easy_setopt :: proc(h: CURL, opt: c.int, #c_vararg args: ..any) -> c.int ---
	curl_easy_perform :: proc(h: CURL) -> c.int ---
	curl_easy_getinfo :: proc(h: CURL, info: c.int, #c_vararg args: ..any) -> c.int ---
	curl_easy_strerror :: proc(code: c.int) -> cstring ---
}

CURL_GLOBAL_ALL :: 3
OPT_TIMEOUT :: 13
OPT_CONNECTTIMEOUT :: 78
OPT_NOSIGNAL :: 99
OPT_URL :: 10002
OPT_WRITEDATA :: 10001
OPT_USERAGENT :: 10018
OPT_HTTPHEADER :: 10023
OPT_ACCEPT_ENCODING :: 10102
OPT_OPENSOCKETDATA :: 10164
OPT_PROTOCOLS_STR :: 10318
OPT_WRITEFUNCTION :: 20011
OPT_OPENSOCKETFUNCTION :: 20163
INFO_CONTENT_TYPE :: 0x100012
INFO_REDIRECT_URL :: 0x10001F
INFO_RESPONSE_CODE :: 0x200002

USER_AGENT :: "saguri/0.1 (personal search crawler)"
MAX_BODY :: 4 << 20

Response :: struct {
	status:       int, // 0 なら通信自体の失敗
	content_type: string,
	redirect:     string,
	body:         []u8,
	error:        string,
}

@(private = "file")
Sink :: struct {
	ctx:  runtime.Context,
	data: [dynamic]u8,
	full: bool,
}

@(private = "file")
on_write :: proc "c" (p: [^]u8, size, n: c.size_t, user: rawptr) -> c.size_t {
	s := (^Sink)(user)
	context = s.ctx
	total := int(size * n)
	room := MAX_BODY - len(s.data)
	append(&s.data, ..p[:min(room, total)])
	if total > room {
		s.full = true
		return 0 // 上限を超えたら打ち切り、そこまでを使う
	}
	return c.size_t(total)
}

@(private = "file")
Curl_Sockaddr :: struct {
	family, socktype, protocol: c.int,
	addrlen:                    c.uint,
	addr:                       [128]u8,
}

// 名前解決のあとの実際の接続先で判定するので、内部アドレスを指す公開 DNS 名も防げる。
@(private = "file")
on_open_socket :: proc "c" (user: rawptr, purpose: c.int, a: ^Curl_Sockaddr) -> c.int {
	if a.family == AF_INET && is_private_v4([4]u8{a.addr[4], a.addr[5], a.addr[6], a.addr[7]}) {
		return -1
	}
	if a.family == AF_INET6 {
		ip: [16]u8
		for i in 0 ..< 16 {ip[i] = a.addr[8 + i]}
		if is_private_v6(ip) {
			return -1
		}
	}
	return socket(a.family, a.socktype | SOCK_CLOEXEC, a.protocol)
}

is_private_v4 :: proc "contextless" (ip: [4]u8) -> bool {
	switch ip[0] {
	case 0, 10, 127:
		return true
	case 100:
		return ip[1] >= 64 && ip[1] < 128
	case 169:
		return ip[1] == 254
	case 172:
		return ip[1] >= 16 && ip[1] < 32
	case 192:
		return ip[1] == 168
	}
	return ip[0] >= 224
}

is_private_v6 :: proc "contextless" (ip: [16]u8) -> bool {
	zeros := 0
	for zeros < 16 && ip[zeros] == 0 {zeros += 1}
	if zeros >= 15 {
		return true // :: と ::1
	}
	if zeros == 10 && ip[10] == 0xFF && ip[11] == 0xFF {
		return is_private_v4({ip[12], ip[13], ip[14], ip[15]})
	}
	if zeros == 12 {
		return is_private_v4({ip[12], ip[13], ip[14], ip[15]})
	}
	return (ip[0] & 0xFE) == 0xFC || (ip[0] == 0xFE && (ip[1] & 0xC0) == 0x80) || ip[0] == 0xFF
}

Fetcher :: struct {
	h:             CURL,
	allow_private: bool,
	proxied:       bool,
}

fetcher_make :: proc(allow_private: bool) -> Fetcher {
	proxied := false
	for name in ([]string{"https_proxy", "HTTPS_PROXY", "http_proxy", "all_proxy", "ALL_PROXY"}) {
		proxied |= os.get_env(name, context.temp_allocator) != ""
	}
	return {curl_easy_init(), allow_private, proxied}
}

fetcher_destroy :: proc(f: ^Fetcher) {
	curl_easy_cleanup(f.h)
}

// リダイレクトは追わずに行き先を返す。呼び出し側が robots.txt と範囲を確かめ直すため。
fetch :: proc(f: ^Fetcher, url: string) -> (r: Response) {
	if !f.allow_private {
		// プロキシ経由では接続先がプロキシになるため、名前だけでも確かめる
		if u, ok := parse_url(url); !ok || is_local_name(host_name(u.host)) {
			r.error = "ローカルのアドレスは対象外です"
			return
		}
	}
	sink := Sink{ctx = context, data = make([dynamic]u8, context.temp_allocator)}
	h := f.h
	curl_easy_reset(h)
	curl_easy_setopt(h, OPT_URL, strings.clone_to_cstring(url, context.temp_allocator))
	curl_easy_setopt(h, OPT_USERAGENT, cstring(USER_AGENT))
	curl_easy_setopt(h, OPT_ACCEPT_ENCODING, cstring(""))
	curl_easy_setopt(h, OPT_PROTOCOLS_STR, cstring("http,https"))
	curl_easy_setopt(h, OPT_CONNECTTIMEOUT, c.long(10))
	curl_easy_setopt(h, OPT_TIMEOUT, c.long(30))
	curl_easy_setopt(h, OPT_NOSIGNAL, c.long(1))
	curl_easy_setopt(h, OPT_WRITEFUNCTION, rawptr(on_write))
	curl_easy_setopt(h, OPT_WRITEDATA, rawptr(&sink))
	if !f.allow_private && !f.proxied {
		curl_easy_setopt(h, OPT_OPENSOCKETFUNCTION, rawptr(on_open_socket))
	}
	code := curl_easy_perform(h)
	if code != 0 && !sink.full {
		r.error = strings.clone_from_cstring(curl_easy_strerror(code), context.temp_allocator)
		return
	}
	status: c.long
	ctype, redirect: cstring
	curl_easy_getinfo(h, INFO_RESPONSE_CODE, rawptr(&status))
	curl_easy_getinfo(h, INFO_CONTENT_TYPE, rawptr(&ctype))
	curl_easy_getinfo(h, INFO_REDIRECT_URL, rawptr(&redirect))
	r.status = int(status)
	r.content_type = strings.clone_from_cstring(ctype, context.temp_allocator)
	r.redirect = strings.clone_from_cstring(redirect, context.temp_allocator)
	r.body = sink.data[:]
	return
}

is_local_name :: proc(h: string) -> bool {
	if h == "localhost" || strings.has_suffix(h, ".localhost") || strings.has_suffix(h, ".local") ||
	   strings.has_suffix(h, ".internal") {
		return true
	}
	if strings.has_prefix(h, "[") {
		return true // IPv6 の直書きは、公開サイトの巡回では使われない
	}
	// 数字だけの表記 (10進・16進・短縮形) は、4 つ組の公開アドレスだけを通す
	numeric := len(h) > 0
	for i in 0 ..< len(h) {
		c := h[i]
		if !(c == '.' || hex_val(c) >= 0 || c == 'x') {numeric = false}
	}
	last := h[strings.last_index_byte(h, '.') + 1:]
	if !numeric || last == "" || last[0] < '0' || last[0] > '9' {
		return false
	}
	ip: [4]u8
	parts := strings.split(h, ".", context.temp_allocator)
	if len(parts) != 4 {
		return true
	}
	for p, i in parts {
		v := 0
		if p == "" || len(p) > 3 || (len(p) > 1 && p[0] == '0') {return true}
		for j in 0 ..< len(p) {
			if p[j] < '0' || p[j] > '9' {return true}
			v = v * 10 + int(p[j] - '0')
		}
		if v > 255 {return true}
		ip[i] = u8(v)
	}
	return is_private_v4(ip)
}

// "text/html; charset=Shift_JIS" から charset を取り出す。
header_charset :: proc(content_type: string) -> string {
	lower := strings.to_lower(content_type, context.temp_allocator)
	i := strings.index(lower, "charset=")
	if i < 0 {
		return ""
	}
	v := lower[i + 8:]
	e := strings.index_byte(v, ';')
	return v if e < 0 else v[:e]
}
