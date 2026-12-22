package saguri

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

USAGE :: `saguri — 自分のための検索エンジン

使い方:
  saguri crawl [選択肢] URL...     Web を巡回して索引に加える
      --max N        保存するページ数の上限 (既定 200)
      --depth N      開始ページからリンクをたどる深さ (既定 3)
      --scope S      host | domain | any (既定 host)
      --delay MS     同じホストへの接続間隔 (既定 1000)
      --jobs N       同時に巡回するホスト数 (既定 4)
      --allow-private  社内・自宅ネットワークのアドレスも許可する
      --quiet        失敗だけを表示する
  saguri index フォルダ...         フォルダ内の文書を索引に加える・更新する
  saguri add --url URL            標準入力の HTML を 1 ページとして加える
  saguri remove URLまたはフォルダ... 指定した文字列で始まる文書を索引から除く
  saguri search [-n N] 検索語...   端末で検索する
  saguri stats                    索引の件数を表示する
  saguri serve --socket PATH      検索画面を Unix ソケットで提供する (kagari が使う)
  saguri serve --port N           検索画面を 127.0.0.1 で提供する (他のブラウザ用)

検索式: 語 "語句" -除外 site:example.com type:web type:local
索引の場所: $SAGURI_DIR、なければ ~/.local/share/saguri`

on_signal :: proc "c" (sig: c.int) {
	sync.atomic_store(&stop_requested, true)
}

die :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintf("saguri: ")
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.println(USAGE)
		os.exit(2)
	}
	umask(0o077) // 索引には個人の文書が入るので、本人だけが読めるようにする
	signal(SIGPIPE, rawptr(uintptr(1)))
	dir := data_dir()
	if err := os.make_directory_all(dir, {.Read_User, .Write_User, .Execute_User}); err != nil && !os.is_dir(dir) {
		die("索引の場所を作れません: %s (%v)", dir, err)
	}
	args := os.args[2:]
	switch os.args[1] {
	case "crawl":
		cmd_crawl(dir, args)
	case "index":
		cmd_index(dir, args)
	case "add":
		cmd_add(dir, args)
	case "remove":
		cmd_remove(dir, args)
	case "search":
		cmd_search(dir, args)
	case "stats":
		ix := index_open(dir)
		fmt.printfln("Web %d 件、PC内 %d 件 (セグメント %d 個) — %s", ix.web, ix.local, len(ix.segs), dir)
	case "serve":
		cmd_serve(dir, args)
	case "help", "-h", "--help":
		fmt.println(USAGE)
	case:
		die("知らないコマンドです: %s (saguri help で一覧)", os.args[1])
	}
}

// Web から来た題名などを端末に出す前に、画面を乗っ取れる制御文字を取り除く。
term_safe :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r in s {
		strings.write_rune(&b, ' ' if r < 0x20 || (r >= 0x7F && r < 0xA0) else r)
	}
	return strings.to_string(b)
}

int_arg :: proc(args: []string, i: ^int, lo, hi: int) -> int {
	i^ += 1
	if i^ >= len(args) {
		die("%s には数値が必要です", args[i^ - 1])
	}
	v, ok := strconv.parse_int(args[i^], 10)
	if !ok || v < lo || v > hi {
		die("%s は %d から %d の数値にしてください", args[i^ - 1], lo, hi)
	}
	return v
}

finish :: proc(w: ^Writer) {
	if err := writer_commit(w); err != nil {
		die("索引を保存できませんでした: %v", err)
	}
}

cmd_crawl :: proc(dir: string, args: []string) {
	opt := DEFAULT_CRAWL
	seeds: [dynamic]string
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--max":
			opt.max_pages = int_arg(args, &i, 1, 1_000_000)
		case "--depth":
			opt.depth = int_arg(args, &i, 0, 100)
		case "--delay":
			opt.delay = time.Duration(int_arg(args, &i, 0, 600_000)) * time.Millisecond
		case "--jobs":
			opt.jobs = int_arg(args, &i, 1, 16)
		case "--allow-private":
			opt.allow_private = true
		case "--quiet":
			opt.quiet = true
		case "--scope":
			i += 1
			switch args[i] if i < len(args) else "" {
			case "host":
				opt.scope = .Host
			case "domain":
				opt.scope = .Domain
			case "any":
				opt.scope = .Any
			case:
				die("--scope は host、domain、any のどれかです")
			}
		case:
			if strings.has_prefix(args[i], "--") {die("知らない選択肢です: %s", args[i])}
			append(&seeds, args[i])
		}
	}
	if len(seeds) == 0 {
		die("巡回を始める URL を指定してください")
	}
	curl_global_init(CURL_GLOBAL_ALL)
	signal(SIGINT, rawptr(on_signal))
	signal(SIGTERM, rawptr(on_signal))
	w := writer_make(dir)
	saved, failed := crawl(&w, seeds[:], opt)
	finish(&w)
	fmt.printfln("%d ページを索引に加えました (取得できなかったもの %d 件)", saved, failed)
	if saved == 0 {
		os.exit(1)
	}
}

cmd_index :: proc(dir: string, args: []string) {
	if len(args) == 0 {
		die("索引に加えるフォルダを指定してください")
	}
	signal(SIGINT, rawptr(on_signal))
	signal(SIGTERM, rawptr(on_signal))
	w := writer_make(dir)
	bad := false
	total: Local_Stats
	for a in args {
		st, ok := index_folder(&w, a)
		bad |= !ok
		total.added += st.added
		total.same += st.same
		total.removed += st.removed
		total.skipped += st.skipped
	}
	finish(&w)
	fmt.printfln(
		"追加・更新 %d 件、変更なし %d 件、削除 %d 件、対象外 %d 件",
		total.added, total.same, total.removed, total.skipped,
	)
	if bad {os.exit(1)}
}

cmd_add :: proc(dir: string, args: []string) {
	if len(args) != 2 || args[0] != "--url" {
		die("使い方: saguri add --url URL < page.html")
	}
	u, ok := parse_url(args[1])
	if !ok {
		die("http または https の URL を指定してください")
	}
	data, err := os.read_entire_file(os.stdin, context.allocator)
	if err != nil {
		die("標準入力を読めません: %v", err)
	}
	page := parse_html(to_utf8(data[:min(len(data), 16 << 20)], sniff_charset(data)))
	if page.text == "" {
		die("本文がありません")
	}
	base := u
	if b, bok := resolve_url(u, page.base); page.base != "" && bok {base = b}
	links := make([dynamic]u64)
	for l in page.links {
		if t, tok := resolve_url(base, l); tok && len(links) < 2000 {append(&links, url_hash(url_string(t)))}
	}
	w := writer_make(dir)
	writer_add(&w, Doc {
		url   = url_string(u),
		title = page.title if page.title != "" else url_string(u),
		text  = page_body(page),
		links = links[:],
		kind  = .Web,
		stamp = time.time_to_unix(time.now()),
	})
	finish(&w)
	fmt.println("このページを索引に加えました")
}

cmd_remove :: proc(dir: string, args: []string) {
	if len(args) == 0 {
		die("除く URL かフォルダを指定してください")
	}
	ix := index_open(dir)
	w := writer_make(dir)
	n := 0
	for a in args {
		prefix := a
		if !strings.contains(a, "://") {
			full, err := os.get_absolute_path(a, context.allocator)
			prefix = file_url(full if err == nil else a)
		}
		for &s in ix.segs {
			for alive, d in s.alive {
				if !alive {continue}
				url := blob_str(&s, s.docs[d].url_off, s.docs[d].url_len)
				if strings.has_prefix(url, prefix) {
					writer_add(&w, Doc{url = url, kind = .Deleted})
					n += 1
				}
			}
		}
	}
	finish(&w)
	fmt.printfln("%d 件を索引から除きました", n)
}

cmd_search :: proc(dir: string, args: []string) {
	args := args
	limit := 10
	if len(args) >= 2 && args[0] == "-n" {
		i := 0
		limit = int_arg(args, &i, 1, 1000)
		args = args[2:]
	}
	if len(args) == 0 {
		die("検索語を指定してください")
	}
	ix := index_open(dir)
	q := parse_query(strings.join(args, " "))
	res := search(ix, q, 0, limit)
	for h, i in res.hits {
		d := doc_get(&ix.segs[h.ref.seg], int(h.ref.doc))
		fmt.printfln("%d. %s\n   %s\n   %s\n", i + 1, term_safe(d.title), term_safe(unescape(d.url)), term_safe(snippet(d.text, q)))
	}
	fmt.printfln("%d 件", res.total)
	if res.total == 0 {os.exit(1)}
}

_ :: runtime
