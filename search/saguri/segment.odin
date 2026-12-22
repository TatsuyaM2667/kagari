package saguri

import "core:c"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import "../text"

// 索引の保存形式。
//
// 索引は書き換えない「セグメント」ファイルの集まりで、MANIFEST が有効なものを列挙する。
// 同じ URL が複数のセグメントにあれば seq の大きい方が有効。削除も、kind = Deleted の
// 文書を新しい seq で足すことで表す。書き手は flock で直列化し、読み手はロックなしで
// MANIFEST の差し替え (rename) だけを見る。

Doc_Kind :: enum u32 {
	Web,
	Local,
	Deleted,
}

Doc :: struct {
	url:   string,
	title: string,
	text:  string,
	links: []u64, // リンク先 URL のハッシュ
	kind:  Doc_Kind,
	stamp: i64, // ローカル文書は更新時刻、Web は取得時刻 (Unix 秒)
	seq:   i64,
}

MAGIC :: 0x31524753 // "SGR1"
FORMAT :: 1

Header :: struct {
	magic, format:                                                       u32,
	doc_count, term_count:                                               u32,
	docs_off, terms_off, post_off, blob_off, links_off, file_size:       u64,
	total_len:                                                           u64,
}

Doc_Rec :: struct {
	url_off, title_off, text_off, links_off: u64,
	url_len, title_len, text_len, links_len: u32,
	seq, stamp:                              i64,
	dl:                                      u32, // 重み付きの語数
	kind:                                    Doc_Kind,
}

Term_Rec :: struct {
	term_off, post_off: u64,
	term_len, post_len: u32,
	df, _:              u32,
}

TITLE_WEIGHT :: 4
HOST_WEIGHT :: 2

@(private = "file")
Posting :: struct {
	bytes:    [dynamic]u8,
	last_doc: u32, // 書き込み済みの最後の文書番号 + 1
	cur_doc:  u32, // 集計中の文書番号 + 1
	cur_tf:   u32,
	df:       u32,
}

// メモリ上で組み立て中のセグメント。
Builder :: struct {
	docs:      [dynamic]Doc_Rec,
	blob:      [dynamic]u8,
	links:     [dynamic]u64,
	terms:     map[string]^Posting,
	total_len: u64,
	lower:     [dynamic]u8,
}

builder_destroy :: proc(b: ^Builder) {
	for k, p in b.terms {
		delete(p.bytes)
		free(p)
		delete(k)
	}
	delete(b.terms)
	delete(b.docs)
	delete(b.blob)
	delete(b.links)
	delete(b.lower)
	b^ = {}
}

url_hash :: proc(url: string) -> u64 {
	return hash.fnv64a(transmute([]u8)url)
}

@(private = "file")
put_varint :: proc(out: ^[dynamic]u8, v: u32) {
	v := v
	for v >= 0x80 {
		append(out, u8(v) | 0x80)
		v >>= 7
	}
	append(out, u8(v))
}

@(private = "file")
posting_flush :: proc(p: ^Posting) {
	if p.cur_doc == 0 {
		return
	}
	put_varint(&p.bytes, p.cur_doc - p.last_doc)
	put_varint(&p.bytes, p.cur_tf)
	p.last_doc = p.cur_doc
	p.cur_doc = 0
	p.cur_tf = 0
	p.df += 1
}

@(private = "file")
index_field :: proc(b: ^Builder, id: u32, s: string, weight: u32) -> (length: u32) {
	// ASCII の小文字化は SIMD で先に済ませる
	resize(&b.lower, len(s))
	ascii_lower(b.lower[:], s)
	tk := text.tokenizer_make(string(b.lower[:]))
	for tok in text.tokenizer_next(&tk) {
		p, found := b.terms[tok.term]
		if !found {
			p = new(Posting)
			b.terms[strings.clone(tok.term)] = p
		}
		if p.cur_doc != id + 1 {
			posting_flush(p)
			p.cur_doc = id + 1
		}
		p.cur_tf += weight
		length += weight
	}
	return
}

builder_add :: proc(b: ^Builder, d: Doc) {
	id := u32(len(b.docs))
	rec := Doc_Rec {
		kind  = d.kind,
		seq   = d.seq,
		stamp = d.stamp,
	}
	put :: proc(b: ^Builder, s: string) -> (u64, u32) {
		off := u64(len(b.blob))
		append(&b.blob, s)
		return off, u32(len(s))
	}
	rec.url_off, rec.url_len = put(b, d.url)
	if d.kind != .Deleted {
		rec.title_off, rec.title_len = put(b, d.title)
		rec.text_off, rec.text_len = put(b, d.text)
		rec.links_off, rec.links_len = u64(len(b.links)), u32(len(d.links))
		append(&b.links, ..d.links)
		rec.dl = index_field(b, id, d.title, TITLE_WEIGHT)
		rec.dl += index_field(b, id, searchable_url(d), HOST_WEIGHT)
		rec.dl += index_field(b, id, d.text, 1)
		b.total_len += u64(rec.dl)
	}
	append(&b.docs, rec)
}

// URL のうち検索語になり得る部分。Web はホスト名、ローカルはファイル名。
@(private = "file")
searchable_url :: proc(d: Doc) -> string {
	if d.kind == .Local {
		p := unescape(d.url)
		return p[strings.last_index_byte(p, '/') + 1:]
	}
	if u, ok := parse_url(d.url); ok {
		return u.host
	}
	return ""
}

builder_write :: proc(b: ^Builder, path: string) -> os.Error {
	keys := make([]string, len(b.terms))
	defer delete(keys)
	i := 0
	for k in b.terms {
		keys[i] = k
		i += 1
	}
	slice.sort(keys)

	recs := make([]Term_Rec, len(keys))
	defer delete(recs)
	posts := make([dynamic]u8)
	defer delete(posts)
	for k, j in keys {
		p := b.terms[k]
		posting_flush(p)
		recs[j] = Term_Rec {
			term_off = u64(len(b.blob)),
			term_len = u32(len(k)),
			post_off = u64(len(posts)),
			post_len = u32(len(p.bytes)),
			df       = p.df,
		}
		append(&b.blob, k)
		append(&posts, ..p.bytes[:])
	}

	h := Header {
		magic      = MAGIC,
		format     = FORMAT,
		doc_count  = u32(len(b.docs)),
		term_count = u32(len(recs)),
		total_len  = b.total_len,
	}
	h.docs_off = size_of(Header)
	h.terms_off = h.docs_off + u64(len(b.docs) * size_of(Doc_Rec))
	h.links_off = h.terms_off + u64(len(recs) * size_of(Term_Rec))
	h.post_off = h.links_off + u64(len(b.links) * size_of(u64))
	h.blob_off = h.post_off + u64(len(posts))
	h.file_size = h.blob_off + u64(len(b.blob))

	tmp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	f := os.open(tmp, {.Write, .Create, .Trunc}, {.Read_User, .Write_User}) or_return
	err := write_parts(
		f,
		slice.bytes_from_ptr(&h, size_of(h)),
		slice.to_bytes(b.docs[:]),
		slice.to_bytes(recs),
		slice.to_bytes(b.links[:]),
		posts[:],
		b.blob[:],
	)
	if err == nil {err = os.sync(f)}
	cerr := os.close(f)
	if err == nil {err = cerr}
	if err != nil {
		os.remove(tmp)
		return err
	}
	return os.rename(tmp, path)
}

@(private = "file")
write_parts :: proc(f: ^os.File, parts: ..[]u8) -> os.Error {
	for part in parts {
		p := part
		for len(p) > 0 {
			n := os.write(f, p) or_return
			p = p[n:]
		}
	}
	return nil
}

// ---------------------------------------------------------------------------
// 読み込み

Segment :: struct {
	name:  string,
	mem:   []u8,
	h:     ^Header,
	docs:  []Doc_Rec,
	terms: []Term_Rec,
	links: []u64,
	posts: []u8,
	blob:  []u8,
	// 以下は索引全体を開いたときに決まる
	alive: []bool,
	norms: []f32,
	rank:  []f32,
	live:  int,
}

segment_open :: proc(dir, name: string) -> (s: Segment, ok: bool) {
	path := strings.concatenate({dir, "/", name}, context.temp_allocator)
	fd := c_open(strings.clone_to_cstring(path, context.temp_allocator), O_RDONLY | O_CLOEXEC)
	if fd < 0 {
		return {}, false
	}
	defer c_close(fd)
	size := lseek(fd, 0, 2)
	if size < size_of(Header) {
		return {}, false
	}
	p := mmap(nil, c.size_t(size), PROT_READ, MAP_PRIVATE, fd, 0)
	if uintptr(p) == MAP_FAILED {
		return {}, false
	}
	s.mem = ([^]u8)(p)[:size]
	s.h = (^Header)(p)
	h := s.h^
	n := u64(size)
	valid :=
		h.magic == MAGIC &&
		h.format == FORMAT &&
		h.file_size == n &&
		h.docs_off == size_of(Header) &&
		h.terms_off == h.docs_off + u64(h.doc_count) * size_of(Doc_Rec) &&
		h.links_off == h.terms_off + u64(h.term_count) * size_of(Term_Rec) &&
		h.links_off <= h.post_off &&
		h.post_off <= h.blob_off &&
		h.blob_off <= n &&
		(h.post_off - h.links_off) % size_of(u64) == 0
	if !valid {
		munmap(p, c.size_t(size))
		return {}, false
	}
	s.docs = slice.from_ptr((^Doc_Rec)(&s.mem[h.docs_off]), int(h.doc_count))
	s.terms = slice.reinterpret([]Term_Rec, s.mem[h.terms_off:h.links_off])
	s.links = slice.reinterpret([]u64, s.mem[h.links_off:h.post_off])
	s.posts = s.mem[h.post_off:h.blob_off]
	s.blob = s.mem[h.blob_off:]
	s.name = strings.clone(name)
	return s, true
}

segment_close :: proc(s: ^Segment) {
	munmap(raw_data(s.mem), c.size_t(len(s.mem)))
	delete(s.name)
	delete(s.alive)
	delete(s.norms)
	delete(s.rank)
	s^ = {}
}

blob_str :: proc(s: ^Segment, off: u64, n: u32) -> string {
	return string(s.blob[off:off + u64(n)])
}

doc_get :: proc(s: ^Segment, id: int) -> Doc {
	r := &s.docs[id]
	return Doc {
		url   = blob_str(s, r.url_off, r.url_len),
		title = blob_str(s, r.title_off, r.title_len),
		text  = blob_str(s, r.text_off, r.text_len),
		links = s.links[r.links_off:r.links_off + u64(r.links_len)],
		kind  = r.kind,
		stamp = r.stamp,
		seq   = r.seq,
	}
}

term_str :: proc(s: ^Segment, i: int) -> string {
	return blob_str(s, s.terms[i].term_off, s.terms[i].term_len)
}

// term 以上になる最初の語の位置。
term_lower_bound :: proc(s: ^Segment, term: string) -> int {
	lo, hi := 0, len(s.terms)
	for lo < hi {
		mid := (lo + hi) / 2
		if term_str(s, mid) < term {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

postings_decode :: proc(s: ^Segment, i: int, docs, tfs: ^[dynamic]u32) {
	t := &s.terms[i]
	p := s.posts[t.post_off:t.post_off + u64(t.post_len)]
	at := 0
	get :: proc(p: []u8, at: ^int) -> (v: u32) {
		for shift: u32 = 0; shift < 35; shift += 7 {
			b := p[at^]
			at^ += 1
			v |= u32(b & 0x7F) << shift
			if b < 0x80 {
				break
			}
		}
		return
	}
	id: u32
	limit := u32(len(s.docs))
	for at < len(p) {
		id += get(p, &at)
		tf := get(p, &at)
		// アセンブラ側は範囲検査をしないので、ここで必ず弾く
		if id == 0 || id > limit {
			return
		}
		append(docs, id - 1)
		append(tfs, tf)
	}
}

// ---------------------------------------------------------------------------
// 書き込み

MERGE_FANIN :: 4
FLUSH_BYTES :: 64 << 20
MAX_SEGMENT_DOCS :: 200_000

Writer :: struct {
	dir:   string,
	b:     Builder,
	mu:    sync.Mutex,
	last:  i64,
	count: int,
	err:   os.Error,
}

writer_make :: proc(dir: string) -> (w: Writer) {
	w.dir = dir
	return
}

// 複数スレッドから呼んでよい。
writer_add :: proc(w: ^Writer, d: Doc) {
	sync.guard(&w.mu)
	d := d
	d.seq = max(time.time_to_unix_nano(time.now()), w.last + 1)
	w.last = d.seq
	builder_add(&w.b, d)
	w.count += 1
	if len(w.b.blob) >= FLUSH_BYTES {
		commit_locked(w)
	}
}

writer_commit :: proc(w: ^Writer) -> os.Error {
	sync.guard(&w.mu)
	commit_locked(w)
	return w.err
}

@(private = "file")
commit_locked :: proc(w: ^Writer) {
	if len(w.b.docs) == 0 {
		return
	}
	defer builder_destroy(&w.b)
	lock := dir_lock(w.dir)
	if lock < 0 {
		w.err = .Permission_Denied
		return
	}
	defer c_close(lock)

	name := fmt.tprintf("seg-%016x.sgr", w.last)
	if err := builder_write(&w.b, fmt.tprintf("%s/%s", w.dir, name)); err != nil {
		w.err = err
		return
	}
	names := manifest_read(w.dir, context.temp_allocator)
	append(&names, name)
	if err := manifest_write(w.dir, names[:]); err != nil {
		w.err = err
		return
	}
	merge_segments(w.dir, &names)
}

@(private = "file")
dir_lock :: proc(dir: string) -> c.int {
	path := fmt.ctprintf("%s/LOCK", dir)
	fd := c_open(path, O_RDWR | O_CREAT | O_CLOEXEC, c.int(0o600))
	if fd >= 0 && flock(fd, LOCK_EX) != 0 {
		c_close(fd)
		return -1
	}
	return fd
}

manifest_read :: proc(dir: string, allocator := context.allocator) -> [dynamic]string {
	names := make([dynamic]string, allocator)
	data, err := os.read_entire_file(fmt.tprintf("%s/MANIFEST", dir), context.temp_allocator)
	if err != nil {
		return names
	}
	rest := string(data)
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, "seg-") && strings.index_byte(line, '/') < 0 {
			append(&names, strings.clone(line, allocator))
		}
	}
	return names
}

@(private = "file")
manifest_write :: proc(dir: string, names: []string) -> os.Error {
	b := strings.builder_make(context.temp_allocator)
	for n in names {
		strings.write_string(&b, n)
		strings.write_byte(&b, '\n')
	}
	path := fmt.tprintf("%s/MANIFEST", dir)
	tmp := fmt.tprintf("%s/MANIFEST.tmp", dir)
	f := os.open(tmp, {.Write, .Create, .Trunc}, {.Read_User, .Write_User}) or_return
	err := write_parts(f, transmute([]u8)strings.to_string(b))
	if err == nil {err = os.sync(f)}
	cerr := os.close(f)
	if err == nil {err = cerr}
	if err != nil {return err}
	return os.rename(tmp, path)
}

// 同じ規模のセグメントが MERGE_FANIN 個たまったら 1 つにまとめる。
// 規模は文書数の対数 (4 倍ごと) で分けるので、書き直しの総量は対数で抑えられる。
@(private = "file")
merge_segments :: proc(dir: string, names: ^[dynamic]string) {
	tier :: proc(docs: int) -> (t: int) {
		for n := docs / 64; n > 0; n /= 4 {
			t += 1
		}
		return
	}
	for {
		opened := make([dynamic]Segment)
		defer {
			for &s in opened {segment_close(&s)}
			delete(opened)
		}
		for n in names {
			if s, ok := segment_open(dir, n); ok {
				append(&opened, s)
			}
		}
		pick: [dynamic]int
		defer delete(pick)
		search: for t in 0 ..= 12 {
			clear(&pick)
			total := 0
			for s, i in opened {
				if tier(len(s.docs)) == t && total + len(s.docs) <= MAX_SEGMENT_DOCS {
					append(&pick, i)
					total += len(s.docs)
				}
			}
			if len(pick) >= MERGE_FANIN {
				break search
			}
			clear(&pick)
		}
		if len(pick) == 0 {
			return
		}

		newest := make(map[u64]i64) // 全セグメントを通した最新の seq
		defer delete(newest)
		for &s in opened {
			for &r in s.docs {
				h := url_hash(blob_str(&s, r.url_off, r.url_len))
				newest[h] = max(newest[h] or_else min(i64), r.seq)
			}
		}
		all := len(pick) == len(opened)
		b: Builder
		defer builder_destroy(&b)
		for i in pick {
			s := &opened[i]
			for j in 0 ..< len(s.docs) {
				d := doc_get(s, j)
				if newest[url_hash(d.url)] != d.seq {
					continue
				}
				// 削除の印は、隠す相手が他に残っていないときだけ捨てられる
				if d.kind == .Deleted && all {
					continue
				}
				builder_add(&b, d)
			}
		}
		name := fmt.tprintf("seg-%016x-m.sgr", time.time_to_unix_nano(time.now()))
		if builder_write(&b, fmt.tprintf("%s/%s", dir, name)) != nil {
			return // 統合は最適化なので、失敗しても元のままで使える
		}
		keep := make([dynamic]string, context.temp_allocator)
		old := make([dynamic]string, context.temp_allocator)
		for s, i in opened {
			append(&old if slice.contains(pick[:], i) else &keep, strings.clone(s.name, context.temp_allocator))
		}
		append(&keep, name)
		if manifest_write(dir, keep[:]) != nil {
			return
		}
		for n in old {
			os.remove(fmt.tprintf("%s/%s", dir, n))
		}
		clear(names)
		append(names, ..keep[:])
	}
}
