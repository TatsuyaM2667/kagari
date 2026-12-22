package saguri

import "core:math"
import "core:slice"
import "core:strings"

import "../text"

Term :: struct {
	text:   string,
	prefix: bool, // 1 文字の日本語は前方一致で探す
}

Query :: struct {
	terms:    []Term,
	phrases:  []string, // 正規化済み。すべて含む文書だけを返す
	excludes: []string, // 正規化済み。含む文書を除く
	whole:    string,   // 検索語全体を正規化したもの。丸ごと一致の加点に使う
	site:     string,
	kind:     Maybe(Doc_Kind),
}

Hit :: struct {
	ref:   Ref,
	score: f32,
}

Results :: struct {
	hits:  []Hit, // 要求されたページの分だけ
	total: int,
}

normalize :: proc(s: string, allocator := context.temp_allocator) -> string {
	buf := make([]u8, len(s) * 3 + 8, allocator)
	return string(buf[:text.normalize_into(buf, s)])
}

// 検索式: 語 語 "句" -除外 -"除外句" site:example.com type:web|local
parse_query :: proc(input: string) -> (q: Query) {
	terms := make([dynamic]Term, context.temp_allocator)
	phrases := make([dynamic]string, context.temp_allocator)
	excludes := make([dynamic]string, context.temp_allocator)
	words := strings.builder_make(context.temp_allocator)

	s, _ := strings.replace_all(input, "\u3000", " ", context.temp_allocator)
	s = clip(s, 512)
	for i := 0; i < len(s); {
		if s[i] == ' ' || s[i] == '\t' {
			i += 1
			continue
		}
		neg := s[i] == '-' && i + 1 < len(s) && s[i + 1] != ' '
		if neg {i += 1}
		part: string
		quoted := s[i] == '"'
		if quoted {
			i += 1
			e := strings.index_byte(s[i:], '"')
			part = s[i:] if e < 0 else s[i:i + e]
			i = len(s) if e < 0 else i + e + 1
		} else {
			e := strings.index_any(s[i:], " \t")
			part = s[i:] if e < 0 else s[i:i + e]
			i += len(part)
		}
		if !quoted && !neg {
			if strings.has_prefix(part, "site:") {
				q.site = strings.to_lower(part[5:], context.temp_allocator)
				continue
			}
			if part == "type:web" {q.kind = Doc_Kind.Web; continue}
			if part == "type:local" {q.kind = Doc_Kind.Local; continue}
		}
		n := normalize(part)
		if n == "" {
			continue
		}
		if neg {
			append(&excludes, n)
			continue
		}
		if quoted {
			append(&phrases, n)
		}
		if strings.builder_len(words) > 0 {strings.write_byte(&words, ' ')}
		strings.write_string(&words, n)
		add_terms(&terms, part)
	}
	q.terms = terms[:]
	q.phrases = phrases[:]
	q.excludes = excludes[:]
	q.whole = strings.to_string(words)
	return
}

@(private = "file")
add_terms :: proc(terms: ^[dynamic]Term, s: string) {
	tk := text.tokenizer_make(s)
	next: for tok in text.tokenizer_next(&tk) {
		if tok.kind == .Tail && tok.run_len > 1 {
			continue // 直前の 2 文字組に含まれている
		}
		for t in terms {
			if t.text == tok.term {continue next}
		}
		if len(terms) < 64 {
			append(terms, Term{strings.clone(tok.term, context.temp_allocator), tok.kind == .Tail})
		}
	}
}

MIN_COVER :: 0.55 // 検索語の重みのうち、これ以上を含む文書だけを候補にする

search :: proc(ix: ^Index, q: Query, offset, limit: int) -> (res: Results) {
	n_docs := f32(ix.web + ix.local)
	if n_docs == 0 || len(q.terms) == 0 {
		return
	}
	docs := make([dynamic]u32)
	tfs := make([dynamic]u32)
	defer {delete(docs); delete(tfs)}

	// 語ごとの出現文書数を全セグメントで合計し、珍しい語ほど重くする
	idf := make([]f32, len(q.terms), context.temp_allocator)
	idf_sum: f32
	for t, i in q.terms {
		df: u32
		for &s in ix.segs {
			from, to := term_range(&s, t)
			for k in from ..< to {df += s.terms[k].df}
		}
		d := min(f32(df), n_docs)
		idf[i] = math.ln(1 + (n_docs - d + 0.5) / (d + 0.5))
		idf_sum += idf[i]
	}

	hits := make([dynamic]Hit)
	defer delete(hits)
	for &s, si in ix.segs {
		if s.live == 0 {continue}
		scores := make([]f32, len(s.docs))
		cover := make([]f32, len(s.docs))
		defer {delete(scores); delete(cover)}
		for t, i in q.terms {
			from, to := term_range(&s, t)
			if from == to {continue}
			clear(&docs)
			clear(&tfs)
			if to - from == 1 {
				postings_decode(&s, from, &docs, &tfs)
			} else {
				union_postings(&s, from, to, &docs, &tfs)
			}
			bm25_accumulate(scores, cover, docs[:], tfs[:], s.norms, idf[i], BM25_K1 + 1)
		}
		for score, d in scores {
			if score <= 0 || !s.alive[d] {continue}
			c := cover[d] / idf_sum
			if c < MIN_COVER {continue}
			rec := &s.docs[d]
			if k, ok := q.kind.?; ok && rec.kind != k {continue}
			if q.site != "" && !site_matches(blob_str(&s, rec.url_off, rec.url_len), q.site) {continue}
			append(&hits, Hit{Ref{i32(si), i32(d)}, score * c * c * s.rank[d]})
		}
	}
	by_score :: proc(a, b: Hit) -> bool {
		if a.score != b.score {return a.score > b.score}
		return a.ref.seg < b.ref.seg || (a.ref.seg == b.ref.seg && a.ref.doc < b.ref.doc)
	}
	slice.sort_by(hits[:], by_score)

	buf := make([dynamic]u8)
	defer delete(buf)
	if len(q.phrases) > 0 || len(q.excludes) > 0 {
		kept := 0
		filter: for h in hits {
			body := normalized_doc(ix, h.ref, &buf)
			for p in q.phrases {
				if find(body, p) < 0 {continue filter}
			}
			for p in q.excludes {
				if find(body, p) >= 0 {continue filter}
			}
			hits[kept] = h
			kept += 1
		}
		resize(&hits, kept)
	}

	// 上位だけ、検索語が丸ごと現れるかを本文で確かめて並べ直す
	RERANK :: 100
	top := hits[:min(len(hits), RERANK)]
	if len(q.terms) > 1 {
		for &h in top {
			s := &ix.segs[h.ref.seg]
			r := &s.docs[h.ref.doc]
			title := normalize(blob_str(s, r.title_off, r.title_len))
			if find(title, q.whole) >= 0 {
				h.score *= 1.6
			} else if find(normalized_doc(ix, h.ref, &buf), q.whole) >= 0 {
				h.score *= 1.25
			}
		}
		slice.sort_by(top, by_score)
	}

	res.total = len(hits)
	from := min(offset, len(hits))
	res.hits = slice.clone(hits[from:min(from + limit, len(hits))], context.temp_allocator)
	return
}

@(private = "file")
term_range :: proc(s: ^Segment, t: Term) -> (from, to: int) {
	from = term_lower_bound(s, t.text)
	to = from
	if t.prefix {
		for to < len(s.terms) && strings.has_prefix(term_str(s, to), t.text) {to += 1}
	} else if from < len(s.terms) && term_str(s, from) == t.text {
		to = from + 1
	}
	return
}

// 前方一致した複数の語を 1 つの語とみなして合算する。
@(private = "file")
union_postings :: proc(s: ^Segment, from, to: int, docs, tfs: ^[dynamic]u32) {
	d := make([dynamic]u32)
	f := make([dynamic]u32)
	sum := make([]u32, len(s.docs))
	defer {delete(d); delete(f); delete(sum)}
	for k in from ..< to {
		clear(&d)
		clear(&f)
		postings_decode(s, k, &d, &f)
		for id, i in d {sum[id] += f[i]}
	}
	for v, id in sum {
		if v > 0 {
			append(docs, u32(id))
			append(tfs, v)
		}
	}
}

@(private = "file")
normalized_doc :: proc(ix: ^Index, ref: Ref, buf: ^[dynamic]u8) -> string {
	s := &ix.segs[ref.seg]
	r := &s.docs[ref.doc]
	resize(buf, int(r.title_len + r.text_len) * 3 + 32)
	n := text.normalize_into(buf[:], blob_str(s, r.title_off, r.title_len))
	buf[n] = '\n' // 題名と本文をまたいだ一致を防ぐ
	n += 1
	n += text.normalize_into(buf[n:], blob_str(s, r.text_off, r.text_len))
	return string(buf[:n])
}

site_matches :: proc(url, site: string) -> bool {
	u, ok := parse_url(url)
	if !ok {
		return false
	}
	h := host_name(u.host)
	if h == site {
		return true
	}
	return len(h) > len(site) && strings.has_suffix(h, site) && h[len(h) - len(site) - 1] == '.'
}

// 検索語が最も多く集まる部分を本文から切り出す。
snippet :: proc(body: string, q: Query, width := 330) -> string {
	SCAN :: 64 * 1024
	Mark :: struct {pos, term: int}
	marks := make([dynamic]Mark, context.temp_allocator)
	src := clip(body, SCAN)
	tk := text.tokenizer_make(src)
	scan: for tok in text.tokenizer_next(&tk) {
		for t, i in q.terms {
			if tok.term == t.text || (t.prefix && strings.has_prefix(tok.term, t.text)) {
				append(&marks, Mark{tok.start, i})
				if len(marks) >= 2000 {break scan}
				break
			}
		}
	}
	best, best_score := 0, 0
	for m, i in marks {
		seen: u64
		score := 0
		for j := i; j < len(marks) && marks[j].pos < m.pos + width; j += 1 {
			bit := u64(1) << uint(marks[j].term)
			score += 1 if seen & bit != 0 else 10
			seen |= bit
		}
		if score > best_score {
			best, best_score = m.pos, score
		}
	}
	// 少し手前から始める。近くに文の切れ目があればそこに合わせる
	a := max(0, best - 60)
	for a > 0 && (src[a] & 0xC0) == 0x80 {a -= 1}
	for i := best - 1; i >= a && i > 0; i -= 1 {
		if src[i] == '\n' {
			a = i + 1
			break
		}
		if i >= 2 && src[i - 2:i + 1] == "。" {
			a = i + 1
			break
		}
	}
	out := strings.trim_space(clip(body[a:], width))
	out, _ = strings.replace_all(out, "\n", " ", context.temp_allocator)
	return strings.concatenate({"… " if a > 0 else "", out, " …" if a + width < len(body) else ""}, context.temp_allocator)
}

suggest :: proc(ix: ^Index, input: string, limit: int) -> []Ref {
	n := normalize(input)
	out := make([dynamic]Hit, context.temp_allocator)
	if len(n) < 2 {
		return nil
	}
	for t in ix.title_at {
		title := string(ix.titles[t.off:t.off + t.len])
		at := find(title, n)
		if at < 0 {continue}
		score := ix.segs[t.ref.seg].rank[t.ref.doc]
		if at == 0 {score += 1}
		append(&out, Hit{t.ref, score})
	}
	slice.sort_by(out[:], proc(a, b: Hit) -> bool {return a.score > b.score})
	refs := make([]Ref, min(limit, len(out)), context.temp_allocator)
	for &r, i in refs {r = out[i].ref}
	return refs
}
