package saguri

import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

UI_CSS := #load("ui/ui.css")
UI_JS := #load("ui/ui.js")
UI_WASM := #load("ui/ui.wasm") // search/wasm からビルド時に作られる
UI_ICON := #load("ui/icon.svg")

PAGE_SIZE :: 10
SERVER_THREADS :: 8

CSP :: "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self'; img-src 'self'; connect-src 'self'; form-action 'self'; base-uri 'none'"

@(private = "file")
Server :: struct {
	dir:   string,
	fd:    c.int,
	port:  int, // 0 なら Unix ソケット
	mu:    sync.RW_Mutex,
	ix:    ^Index,
	stamp: time.Time,
}

@(private = "file")
Reply :: struct {
	status: string,
	ctype:  string,
	body:   []u8,
}

cmd_serve :: proc(dir: string, args: []string) {
	sock_path: string
	port := 0
	with_parent := false
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--socket":
			i += 1
			if i < len(args) {sock_path = args[i]}
		case "--port":
			port = int_arg(args, &i, 1, 65535)
		case "--with-parent":
			with_parent = true
		case:
			die("知らない選択肢です: %s", args[i])
		}
	}
	if (sock_path == "") == (port == 0) {
		die("--socket PATH か --port N のどちらかを指定してください")
	}
	if with_parent {
		// 親 (kagari) が異常終了しても残らないようにする
		prctl(PR_SET_PDEATHSIG, c.ulong(SIGTERM))
		if getppid() == 1 {os.exit(0)}
	}
	s := new(Server)
	s.dir = dir
	s.port = port
	s.fd = listen_unix(sock_path) if sock_path != "" else listen_tcp(port)
	s.stamp = manifest_time(dir)
	s.ix = index_open(dir)
	if port != 0 {
		fmt.printfln("http://127.0.0.1:%d/ で待ち受けています", port)
	}
	threads: [SERVER_THREADS]^thread.Thread
	for &t in threads {
		t = thread.create_and_start_with_poly_data(s, serve_loop)
	}
	for t in threads {thread.join(t)}
}

@(private = "file")
listen_unix :: proc(path: string) -> c.int {
	Addr :: struct {
		family: u16,
		path:   [108]u8,
	}
	a := Addr{family = AF_UNIX}
	if len(path) >= len(a.path) {
		die("ソケットのパスが長すぎます: %s", path)
	}
	copy(a.path[:], path)
	unlink(strings.clone_to_cstring(path, context.temp_allocator))
	fd := socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0)
	// umask 077 のもとで作るので、他の利用者は接続できない
	if fd < 0 || bind(fd, &a, size_of(a)) != 0 || listen(fd, 64) != 0 {
		die("ソケットを開けません: %s", path)
	}
	return fd
}

@(private = "file")
listen_tcp :: proc(port: int) -> c.int {
	Addr :: struct {
		family: u16,
		port:   u16be,
		addr:   [4]u8,
		zero:   [8]u8,
	}
	a := Addr{AF_INET, u16be(port), {127, 0, 0, 1}, {}}
	fd := socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0)
	on: c.int = 1
	setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, size_of(on))
	if fd < 0 || bind(fd, &a, size_of(a)) != 0 || listen(fd, 64) != 0 {
		die("ポート %d を開けません", port)
	}
	return fd
}

@(private = "file")
manifest_time :: proc(dir: string) -> time.Time {
	fi, err := os.stat(fmt.tprintf("%s/MANIFEST", dir), context.temp_allocator)
	return fi.modification_time if err == nil else {}
}

@(private = "file")
serve_loop :: proc(s: ^Server) {
	for {
		free_all(context.temp_allocator)
		fd := accept(s.fd, nil, nil)
		if fd < 0 {
			time.sleep(10 * time.Millisecond)
			continue
		}
		tv := [2]i64{5, 0} // 何も送ってこない接続でスレッドを塞がない
		setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, size_of(tv))
		setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, size_of(tv))
		handle(s, fd)
		c_close(fd)
	}
}

@(private = "file")
refresh :: proc(s: ^Server) {
	now := manifest_time(s.dir)
	sync.shared_lock(&s.mu)
	same := now == s.stamp
	sync.shared_unlock(&s.mu)
	if same {return}
	fresh := index_open(s.dir)
	sync.lock(&s.mu)
	old := s.ix
	s.ix, s.stamp = fresh, now
	sync.unlock(&s.mu)
	index_close(old)
}

@(private = "file")
handle :: proc(s: ^Server, fd: c.int) {
	buf: [16 * 1024]u8
	n := 0
	for {
		if n == len(buf) {return}
		got := recv(fd, &buf[n], c.size_t(len(buf) - n), 0)
		if got <= 0 {return}
		n += int(got)
		if strings.index(string(buf[:n]), "\r\n\r\n") >= 0 {break}
	}
	req := string(buf[:n])
	line := req[:strings.index(req, "\r\n")]
	r: Reply
	if s.port != 0 && !host_ok(s, req) {
		// 外部サイトが DNS を 127.0.0.1 に向けて索引を読む攻撃を防ぐ
		r = {"403 Forbidden", "text/plain", transmute([]u8)string("forbidden\n")}
	} else if !strings.has_prefix(line, "GET /") {
		r = {"405 Method Not Allowed", "text/plain", transmute([]u8)string("GET only\n")}
	} else {
		target := line[4:]
		if e := strings.index_byte(target, ' '); e >= 0 {target = target[:e]}
		r = route(s, target)
	}
	head := fmt.tprintf(
		"HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: %s; frame-ancestors 'none'\r\nConnection: close\r\n\r\n",
		r.status, r.ctype, len(r.body), CSP,
	)
	if send_all(fd, transmute([]u8)head) {send_all(fd, r.body)}
}

@(private = "file")
host_ok :: proc(s: ^Server, req: string) -> bool {
	rest := req
	for l in strings.split_lines_iterator(&rest) {
		if len(l) > 5 && strings.equal_fold(l[:5], "host:") {
			h := strings.trim_space(l[5:])
			return h == fmt.tprintf("127.0.0.1:%d", s.port) || h == fmt.tprintf("localhost:%d", s.port)
		}
	}
	return false
}

@(private = "file")
send_all :: proc(fd: c.int, data: []u8) -> bool {
	d := data
	for len(d) > 0 {
		n := send(fd, raw_data(d), c.size_t(len(d)), MSG_NOSIGNAL)
		if n <= 0 {return false}
		d = d[n:]
	}
	return true
}

@(private = "file")
param :: proc(query, name: string) -> string {
	rest := query
	for part in strings.split_iterator(&rest, "&") {
		if len(part) > len(name) && part[len(name)] == '=' && strings.has_prefix(part, name) {
			return unescape(part[len(name) + 1:], true)
		}
	}
	return ""
}

@(private = "file")
route :: proc(s: ^Server, target: string) -> Reply {
	path, query := target, ""
	if i := strings.index_byte(target, '?'); i >= 0 {
		path, query = target[:i], target[i + 1:]
	}
	switch path {
	case "/ui.css":
		return {"200 OK", "text/css; charset=utf-8", UI_CSS}
	case "/ui.js":
		return {"200 OK", "text/javascript; charset=utf-8", UI_JS}
	case "/ui.wasm":
		return {"200 OK", "application/wasm", UI_WASM}
	case "/icon.svg":
		return {"200 OK", "image/svg+xml", UI_ICON}
	}
	refresh(s)
	sync.shared_guard(&s.mu)
	b := strings.builder_make(context.temp_allocator)
	switch path {
	case "/":
		page_home(&b, s.ix)
	case "/search":
		q := param(query, "q")
		if strings.trim_space(q) == "" {
			page_home(&b, s.ix)
		} else {
			p, _ := strconv.parse_int(param(query, "p"), 10)
			page_results(&b, s.ix, q, param(query, "in"), clamp(p, 1, 1000))
		}
	case "/suggest":
		json_suggest(&b, s.ix, param(query, "q"))
		return {"200 OK", "application/json; charset=utf-8", b.buf[:]}
	case "/doc":
		if !page_doc(&b, s.ix, param(query, "u"), param(query, "q")) {
			page_missing(&b, "この文書は索引にありません", "移動または削除された可能性があります。フォルダをもう一度索引に加えると更新されます。")
			return {"404 Not Found", "text/html; charset=utf-8", b.buf[:]}
		}
	case:
		page_missing(&b, "ページがありません", "アドレスを確かめてください。")
		return {"404 Not Found", "text/html; charset=utf-8", b.buf[:]}
	}
	return {"200 OK", "text/html; charset=utf-8", b.buf[:]}
}

// ---------------------------------------------------------------------------
// 画面

W :: strings.write_string

@(private = "file")
esc :: proc(b: ^strings.Builder, s: string) {
	for i in 0 ..< len(s) {
		switch c := s[i]; c {
		case '&': W(b, "&amp;")
		case '<': W(b, "&lt;")
		case '>': W(b, "&gt;")
		case '"': W(b, "&quot;")
		case '\'': W(b, "&#39;")
		case: strings.write_byte(b, c)
		}
	}
}

@(private = "file")
head :: proc(b: ^strings.Builder, title: string) {
	W(b, `<!doctype html><html lang="ja"><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="`)
	W(b, CSP)
	W(b, `"><meta name="viewport" content="width=device-width"><meta name="color-scheme" content="light dark"><title>`)
	esc(b, title)
	W(b, `</title><link rel="icon" href="/icon.svg"><link rel="stylesheet" href="/ui.css"><script type="module" src="/ui.js"></script></head>`)
}

@(private = "file")
search_form :: proc(b: ^strings.Builder, q, scope: string) {
	W(b, `<form class="find" action="/search" role="search"><input type="search" name="q" aria-label="検索語" autocomplete="off" spellcheck="false" value="`)
	esc(b, q)
	W(b, `"`)
	W(b, `>`)
	if scope != "" {
		W(b, `<input type="hidden" name="in" value="`)
		esc(b, scope)
		W(b, `">`)
	}
	W(b, `<button>検索</button><ul class="suggest" hidden></ul></form>`)
}

@(private = "file")
page_home :: proc(b: ^strings.Builder, ix: ^Index) {
	head(b, "saguri")
	W(b, `<body class="home"><main><h1><img src="/icon.svg" alt="" width="44" height="44">saguri</h1>`)
	search_form(b, "", "")
	if ix.web + ix.local == 0 {
		W(b, `<section class="start"><h2>索引はまだ空です</h2><p>saguri は、あなたが集めたページと文書だけを検索します。まず何かを加えてください。</p><ul>`)
		W(b, `<li><b>Web サイト</b>は、開いてからメニューの「このサイトを巡回」を選びます。</li>`)
		W(b, `<li><b>PC内の文書</b>は、メニューの「フォルダを索引に追加」で選びます。</li>`)
		W(b, `<li><b>端末</b>では <code>saguri crawl https://example.com</code> や <code>saguri index ~/Documents</code> が使えます。</li></ul></section>`)
	} else {
		fmt.sbprintf(b, `<p class="count">Web %d ページ、PC内 %d 文書を検索できます</p>`, ix.web, ix.local)
	}
	W(b, `</main></body></html>`)
}

@(private = "file")
scope_link :: proc(b: ^strings.Builder, q, scope, current, label: string) {
	if scope == current {
		W(b, `<b aria-current="page">`)
		W(b, label)
		W(b, `</b>`)
		return
	}
	W(b, `<a href="`)
	results_url(b, q, scope, 1)
	W(b, `">`)
	W(b, label)
	W(b, `</a>`)
}

@(private = "file")
results_url :: proc(b: ^strings.Builder, q, scope: string, page: int) {
	W(b, "/search?q=")
	write_component(b, q)
	if scope != "" {
		W(b, "&amp;in=")
		write_component(b, scope)
	}
	if page > 1 {fmt.sbprintf(b, "&amp;p=%d", page)}
}

@(private = "file")
page_results :: proc(b: ^strings.Builder, ix: ^Index, input, scope: string, page: int) {
	started := time.tick_now()
	q := parse_query(input)
	scope := scope
	switch scope {
	case "web": q.kind = Doc_Kind.Web
	case "local": q.kind = Doc_Kind.Local
	case: scope = ""
	}
	res := search(ix, q, (page - 1) * PAGE_SIZE, PAGE_SIZE)
	ms := time.duration_milliseconds(time.tick_since(started))

	head(b, fmt.tprintf("%s — saguri", input))
	W(b, `<body data-q="`)
	esc(b, input)
	W(b, `"><header><a class="logo" href="/" aria-label="saguri の最初の画面"><img src="/icon.svg" alt="" width="28" height="28"></a>`)
	search_form(b, input, scope)
	W(b, `</header><main><nav class="scope" aria-label="検索対象">`)
	scope_link(b, input, "", scope, "すべて")
	scope_link(b, input, "web", scope, "Web")
	scope_link(b, input, "local", scope, "PC内")
	fmt.sbprintf(b, `<span>%d 件（%.2f ミリ秒）</span></nav>`, res.total, ms)

	if res.total == 0 {
		W(b, `<section class="start"><h2>一致する文書がありません</h2><p>検索できるのは索引に加えたものだけです。語を減らすか、関係するサイトを巡回してから試してください。</p></section>`)
	}
	W(b, `<ol class="hits">`)
	for h in res.hits {
		d := doc_get(&ix.segs[h.ref.seg], int(h.ref.doc))
		W(b, `<li><a class="hl" href="`)
		if d.kind == .Local {
			W(b, "/doc?u=")
			write_component(b, d.url)
			W(b, "&amp;q=")
			write_component(b, input)
		} else {
			esc(b, d.url)
		}
		W(b, `">`)
		esc(b, d.title)
		W(b, `</a><div class="at">`)
		if d.kind == .Local {
			W(b, `<span class="tag">PC内</span>`)
			esc(b, unescape(strings.trim_prefix(d.url, "file://")))
		} else {
			esc(b, clip(unescape(d.url), 160))
		}
		W(b, `</div><p class="hl">`)
		esc(b, snippet(d.text, q))
		W(b, `</p></li>`)
	}
	W(b, `</ol>`)
	last := (res.total + PAGE_SIZE - 1) / PAGE_SIZE
	if last > 1 {
		W(b, `<nav class="pages" aria-label="ページ">`)
		if page > 1 {
			W(b, `<a rel="prev" href="`)
			results_url(b, input, scope, page - 1)
			W(b, `">前へ</a>`)
		}
		fmt.sbprintf(b, `<span>%d / %d</span>`, page, last)
		if page < last {
			W(b, `<a rel="next" href="`)
			results_url(b, input, scope, page + 1)
			W(b, `">次へ</a>`)
		}
		W(b, `</nav>`)
	}
	W(b, `</main></body></html>`)
}

@(private = "file")
page_doc :: proc(b: ^strings.Builder, ix: ^Index, url, q: string) -> bool {
	ref, ok := index_find_url(ix, url)
	if !ok {
		return false
	}
	d := doc_get(&ix.segs[ref.seg], int(ref.doc))
	if d.url != url || d.kind != .Local {
		return false
	}
	head(b, d.title)
	W(b, `<body data-q="`)
	esc(b, q)
	W(b, `"><header><a class="logo" href="/" aria-label="saguri の最初の画面"><img src="/icon.svg" alt="" width="28" height="28"></a>`)
	search_form(b, q, "")
	W(b, `</header><main class="doc"><h1>`)
	esc(b, d.title)
	W(b, `</h1><div class="at"><span class="tag">PC内</span>`)
	esc(b, unescape(strings.trim_prefix(d.url, "file://")))
	W(b, `</div><pre class="hl">`)
	esc(b, d.text)
	W(b, `</pre></main></body></html>`)
	return true
}

@(private = "file")
page_missing :: proc(b: ^strings.Builder, title, msg: string) {
	head(b, title)
	W(b, `<body><header><a class="logo" href="/" aria-label="saguri の最初の画面"><img src="/icon.svg" alt="" width="28" height="28"></a>`)
	search_form(b, "", "")
	W(b, `</header><main><section class="start"><h2>`)
	esc(b, title)
	W(b, `</h2><p>`)
	esc(b, msg)
	W(b, `</p></section></main></body></html>`)
}

@(private = "file")
json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '"', '\\':
			strings.write_byte(b, '\\')
			strings.write_byte(b, c)
		case 0 ..< 0x20:
			fmt.sbprintf(b, "\\u%04x", c)
		case:
			strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
json_suggest :: proc(b: ^strings.Builder, ix: ^Index, q: string) {
	W(b, "[")
	for r, i in suggest(ix, q, 7) {
		s := &ix.segs[r.seg]
		rec := &s.docs[r.doc]
		if i > 0 {W(b, ",")}
		W(b, `{"title":`)
		json_string(b, blob_str(s, rec.title_off, rec.title_len))
		W(b, `,"url":`)
		url := blob_str(s, rec.url_off, rec.url_len)
		if rec.kind == .Local {
			lb := strings.builder_make(context.temp_allocator)
			W(&lb, "/doc?u=")
			write_component(&lb, url)
			W(&lb, "&q=")
			write_component(&lb, q)
			json_string(b, strings.to_string(lb))
			W(b, `,"at":`)
			json_string(b, unescape(strings.trim_prefix(url, "file://")))
		} else {
			json_string(b, url)
			W(b, `,"at":`)
			json_string(b, unescape(url))
		}
		W(b, "}")
	}
	W(b, "]")
}
