package saguri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

MAX_FILE :: 5 << 20

Local_Stats :: struct {
	added, same, removed, skipped: int,
}

// フォルダの文書を索引に入れる。前回から変わっていないファイルは読まず、
// 消えたファイルは索引からも除く。
index_folder :: proc(w: ^Writer, root: string) -> (st: Local_Stats, ok: bool) {
	info, err := os.stat(root, context.allocator)
	if err != nil {
		fmt.eprintfln("開けません: %s", root)
		return
	}
	ix := index_open(w.dir)
	defer index_close(ix)
	present := make(map[u64]bool)
	defer delete(present)

	if info.type == .Regular {
		add_file(w, ix, info, &present, &st)
		return st, true
	}
	complete := walk(w, ix, info.fullpath, &present, &st)
	// 読めないフォルダがあったときは、消えたのか読めないだけなのか区別できないので削除しない
	if complete && !stop_requested {
		prefix := file_url(info.fullpath)
		if !strings.has_suffix(prefix, "/") {
			prefix = strings.concatenate({prefix, "/"})
		}
		prefix = strings.clone(prefix)
		for h, r in ix.by_url {
			if present[h] {continue}
			s := &ix.segs[r.seg]
			rec := &s.docs[r.doc]
			url := blob_str(s, rec.url_off, rec.url_len)
			if rec.kind == .Local && strings.has_prefix(url, prefix) {
				writer_add(w, Doc{url = url, kind = .Deleted})
				st.removed += 1
			}
		}
	}
	return st, true
}

@(private = "file")
walk :: proc(w: ^Writer, ix: ^Index, dir: string, present: ^map[u64]bool, st: ^Local_Stats) -> (complete: bool) {
	list, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil {
		fmt.eprintfln("読めないフォルダを飛ばします: %s", dir)
		return false
	}
	defer os.file_info_slice_delete(list, context.allocator)
	complete = true
	for fi in list {
		if stop_requested {return false}
		// 隠しファイルには鍵や設定が多いので対象にしない
		if strings.has_prefix(fi.name, ".") {continue}
		#partial switch fi.type {
		case .Directory:
			switch fi.name {
			case "node_modules", "target", "__pycache__", "zig-out":
				continue
			}
			complete &= walk(w, ix, fi.fullpath, present, st)
		case .Regular:
			add_file(w, ix, fi, present, st)
			free_all(context.temp_allocator)
		}
	}
	return
}

@(private = "file")
Format :: enum {None, Plain, Markdown, Html}

@(private = "file")
file_format :: proc(name: string) -> Format {
	dot := strings.last_index_byte(name, '.')
	if dot < 0 {
		switch name {
		case "README", "NEWS", "CHANGELOG", "TODO", "NOTES", "AUTHORS", "LICENSE", "COPYING":
			return .Plain
		}
		return .None
	}
	switch strings.to_lower(name[dot + 1:], context.temp_allocator) {
	case "md", "markdown", "mkd":
		return .Markdown
	case "txt", "text", "org", "rst", "adoc", "tex":
		return .Plain
	case "html", "htm", "xhtml":
		return .Html
	}
	return .None
}

@(private = "file")
add_file :: proc(w: ^Writer, ix: ^Index, fi: os.File_Info, present: ^map[u64]bool, st: ^Local_Stats) {
	format := file_format(fi.name)
	if format == .None {return}
	if fi.size > MAX_FILE {
		st.skipped += 1
		return
	}
	url := file_url(fi.fullpath)
	h := url_hash(url)
	stamp := time.time_to_unix(fi.modification_time)
	if r, ok := ix.by_url[h]; ok && ix.segs[r.seg].docs[r.doc].stamp == stamp {
		present[h] = true
		st.same += 1
		return
	}
	data, err := os.read_entire_file(fi.fullpath, context.temp_allocator)
	if err != nil {
		present[h] = true // 読めないだけなら前回の内容を残す
		st.skipped += 1
		return
	}
	doc, ok := make_local_doc(data, fi.name, format)
	if !ok {
		st.skipped += 1
		return
	}
	present[h] = true
	doc.url = url
	doc.stamp = stamp
	writer_add(w, doc)
	st.added += 1
}

@(private = "file")
make_local_doc :: proc(data: []u8, name: string, format: Format) -> (d: Doc, ok: bool) {
	hint := sniff_charset(data) if format == .Html else ""
	src := to_utf8(data, hint)
	if strings.trim_space(src) == "" || strings.index_byte(clip(src, 4096), 0) >= 0 {
		return // 空か、拡張子に反してバイナリ
	}
	d.kind = .Local
	d.title = name
	if format == .Html {
		p := parse_html(src)
		if p.title != "" {d.title = p.title}
		d.text = page_body(p)
		return d, d.text != ""
	}
	d.text = clip(src, MAX_TEXT)
	if format == .Markdown {
		rest := clip(src, 4096)
		for line in strings.split_lines_iterator(&rest) {
			if strings.has_prefix(line, "# ") {
				d.title = clip(strings.trim(line, "# \t"), 300)
				break
			}
		}
	}
	return d, true
}
