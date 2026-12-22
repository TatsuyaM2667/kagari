package saguri

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

Scope :: enum {
	Host,   // 開始ページと同じホストだけ
	Domain, // 同じドメイン (docs.example.com と www.example.com など)
	Any,    // 制限なし
}

Crawl_Options :: struct {
	max_pages:     int,
	depth:         int,
	jobs:          int,
	delay:         time.Duration,
	scope:         Scope,
	allow_private: bool,
	quiet:         bool,
}

DEFAULT_CRAWL :: Crawl_Options {
	max_pages = 200,
	depth     = 3,
	jobs      = 4,
	delay     = time.Second,
	scope     = .Host,
}

@(private = "file")
Item :: struct {
	url:       string,
	depth:     int,
	redirects: int,
}

@(private = "file")
Host :: struct {
	busy:         bool,
	robots_ready: bool,
	robots:       Robots,
	next:         time.Tick,
	failures:     int,
}

@(private = "file")
Crawler :: struct {
	opt:     Crawl_Options,
	w:       ^Writer,
	mu:      sync.Mutex,
	queue:   [dynamic]Item,
	seen:    map[string]bool,
	hosts:   map[string]^Host,
	allowed: map[string]bool, // 範囲内とみなすホストまたはドメイン
	content: map[u64]bool,    // 本文が同じページの重複を省く
	active:  int,
	saved:   int,
	failed:  int,
}

stop_requested: bool

crawl :: proc(w: ^Writer, seeds: []string, opt: Crawl_Options) -> (saved, failed: int) {
	c := new(Crawler)
	c.opt = opt
	c.w = w
	for s in seeds {
		s := s
		if !strings.contains(s, "://") {
			s = strings.concatenate({"https://", s}, context.temp_allocator)
		}
		u, ok := parse_url(s)
		if !ok {
			fmt.eprintfln("URL として読めません: %s", s)
			c.failed += 1
			continue
		}
		c.allowed[strings.clone(scope_key(opt.scope, u.host))] = true
		push(c, u, 0, 0)
	}
	jobs := clamp(opt.jobs, 1, 16)
	threads := make([]^thread.Thread, jobs)
	for &t in threads {
		t = thread.create_and_start_with_poly_data(c, worker)
	}
	for t in threads {
		thread.join(t)
		thread.destroy(t)
	}
	return c.saved, c.failed
}

@(private = "file")
scope_key :: proc(scope: Scope, host: string) -> string {
	return host if scope == .Host else site_domain(host)
}

// c.mu を持った状態 (または単一スレッド) で呼ぶ。
@(private = "file")
push :: proc(c: ^Crawler, u: Url, depth, redirects: int) {
	if len(c.queue) > c.opt.max_pages * 50 {
		return
	}
	if c.opt.scope != .Any && !c.allowed[scope_key(c.opt.scope, u.host)] {
		return
	}
	if is_binary_path(u.path) {
		return
	}
	s := url_string(u)
	if len(s) > 2000 || c.seen[s] {
		return
	}
	s = strings.clone(s)
	c.seen[s] = true
	append(&c.queue, Item{s, depth, redirects})
}

@(private = "file")
is_binary_path :: proc(path: string) -> bool {
	dot := strings.last_index_byte(path, '.')
	if dot < 0 || len(path) - dot > 6 {
		return false
	}
	switch strings.to_lower(path[dot + 1:], context.temp_allocator) {
	case "jpg", "jpeg", "png", "gif", "webp", "avif", "svg", "ico", "bmp", "mp3", "mp4", "webm", "ogg", "wav",
	     "flac", "mov", "avi", "zip", "gz", "xz", "bz2", "zst", "tar", "7z", "rar", "iso", "exe", "msi", "dmg",
	     "deb", "rpm", "apk", "pdf", "css", "js", "mjs", "json", "xml", "rss", "atom", "woff", "woff2", "ttf",
	     "otf", "wasm", "bin", "doc", "docx", "xls", "xlsx", "ppt", "pptx":
		return true
	}
	return false
}

@(private = "file")
worker :: proc(c: ^Crawler) {
	f := fetcher_make(c.opt.allow_private)
	defer fetcher_destroy(&f)
	for {
		free_all(context.temp_allocator)
		item: Item
		host: ^Host
		{
			sync.guard(&c.mu)
			if sync.atomic_load(&stop_requested) || c.saved >= c.opt.max_pages ||
			   (len(c.queue) == 0 && c.active == 0) {
				return
			}
			now := time.tick_now()
			// 1 つのホストには同時に 1 本だけ、間隔をあけて接続する
			if c.saved + c.active < c.opt.max_pages {
				for it, i in c.queue {
					u, _ := parse_url(it.url)
					h, known := c.hosts[u.host]
					if !known {
						h = new(Host)
						c.hosts[strings.clone(u.host)] = h
					}
					if h.busy || time.tick_diff(now, h.next) > 0 {continue}
					item, host = it, h
					h.busy = true
					c.active += 1
					ordered_remove(&c.queue, i)
					break
				}
			}
		}
		if host == nil {
			time.sleep(20 * time.Millisecond)
			continue
		}
		visit(c, &f, item, host)
		{
			sync.guard(&c.mu)
			host.busy = false
			delay := max(c.opt.delay, time.Duration(host.robots.delay * f64(time.Second)))
			host.next = time.tick_add(time.tick_now(), delay)
			c.active -= 1
		}
	}
}

@(private = "file")
note :: proc(c: ^Crawler, ok: bool, url, msg: string) {
	sync.guard(&c.mu)
	if !ok {c.failed += 1}
	if !c.opt.quiet || !ok {
		fmt.printfln("%s %s  %s", "取得" if ok else "失敗", term_safe(url), term_safe(msg))
	}
}

@(private = "file")
visit :: proc(c: ^Crawler, f: ^Fetcher, item: Item, host: ^Host) {
	u, _ := parse_url(item.url)
	if !host.robots_ready {
		r := fetch_robots(f, u)
		host.robots = r
		host.robots_ready = true
		time.sleep(min(c.opt.delay, time.Second))
	}
	target := strings.concatenate({u.path, "?", u.query}, context.temp_allocator) if u.query != "" else u.path
	if !robots_allows(host.robots, target) {
		note(c, false, item.url, "robots.txt により対象外")
		return
	}
	r := fetch(f, item.url)
	if r.status == 0 || r.status == 429 || r.status >= 500 {
		note(c, false, item.url, r.error if r.status == 0 else fmt.tprintf("HTTP %d", r.status))
		host.failures += 1
		if host.failures >= 5 && !host.robots.deny_all {
			host.robots.deny_all = true
			note(c, false, u.host, "失敗が続いたため、このホストの巡回をやめます")
		}
		return
	}
	host.failures = 0
	if r.status >= 300 && r.status < 400 {
		if next, ok := parse_url(r.redirect); ok && item.redirects < 5 {
			sync.guard(&c.mu)
			if item.depth == 0 {
				// example.com -> www.example.com のような開始ページの転送先は範囲に含める
				key := scope_key(c.opt.scope, next.host)
				if !c.allowed[key] {c.allowed[strings.clone(key)] = true}
			}
			push(c, next, item.depth, item.redirects + 1)
		}
		return
	}
	if r.status != 200 {
		note(c, false, item.url, fmt.tprintf("HTTP %d", r.status))
		return
	}
	ctype := strings.to_lower(r.content_type, context.temp_allocator)
	is_html := strings.contains(ctype, "html") || ctype == ""
	if !is_html && !strings.has_prefix(ctype, "text/plain") {
		return
	}
	hint := header_charset(r.content_type)
	if hint == "" && is_html {hint = sniff_charset(r.body)}
	src := to_utf8(r.body, hint)

	page: Page
	if is_html {
		page = parse_html(src)
	} else {
		page.text = clip(src, MAX_TEXT)
	}
	base := u
	if b, ok := resolve_url(u, page.base); page.base != "" && ok {base = b}

	hashes := make([dynamic]u64, context.temp_allocator)
	targets := make([dynamic]Url, context.temp_allocator)
	if !page.nofollow {
		for l in page.links {
			if len(hashes) >= 2000 {break}
			if t, ok := resolve_url(base, l); ok {
				append(&hashes, url_hash(url_string(t)))
				append(&targets, t)
			}
		}
	}
	text_hash := url_hash(page.text)
	duplicate := false
	{
		sync.guard(&c.mu)
		if item.depth < c.opt.depth {
			for t in targets {push(c, t, item.depth + 1, 0)}
		}
		duplicate = c.content[text_hash]
		c.content[text_hash] = true
		if c.saved >= c.opt.max_pages {return}
		if !page.noindex && !duplicate && page.text != "" {c.saved += 1}
	}
	if page.noindex || duplicate || page.text == "" {
		return
	}
	title := page.title if page.title != "" else item.url
	writer_add(c.w, Doc {
		url   = item.url,
		title = title,
		text  = page_body(page),
		links = hashes[:],
		kind  = .Web,
		stamp = time.time_to_unix(time.now()),
	})
	note(c, true, item.url, title)
}

// 説明文が本文にない場合だけ先頭に足す。
page_body :: proc(p: Page) -> string {
	if p.description == "" || strings.contains(p.text, p.description) {
		return p.text
	}
	return clip(strings.concatenate({p.description, "\n", p.text}, context.temp_allocator), MAX_TEXT)
}

@(private = "file")
fetch_robots :: proc(f: ^Fetcher, u: Url) -> Robots {
	url := strings.concatenate({u.scheme, "://", u.host, "/robots.txt"}, context.temp_allocator)
	for _ in 0 ..< 5 {
		r := fetch(f, url)
		switch {
		case r.status == 200:
			return parse_robots(string(r.body[:min(len(r.body), 512 * 1024)]))
		case r.status >= 300 && r.status < 400 && r.redirect != "":
			url = r.redirect
		case r.status >= 400 && r.status < 500 && r.status != 429:
			return {} // robots.txt なし。制限なしとみなす
		case r.status == 0:
			return {} // 接続できない。本体の取得でも失敗し、そちらで報告される
		case:
			return {deny_all = true} // サーバー障害中は巡回しない
		}
	}
	return {}
}
