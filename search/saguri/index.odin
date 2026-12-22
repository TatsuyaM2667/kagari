package saguri

import "core:math"
import "core:os"
import "core:strings"
import "core:time"

import "../text"

BM25_K1 :: 1.2
BM25_B :: 0.6 // 重み付きの長さを使うので標準の 0.75 より弱める

Ref :: struct {
	seg, doc: i32,
}

Index :: struct {
	segs:    []Segment,
	by_url:  map[u64]Ref,
	web:     int,
	local:   int,
	avg_len: f32,
	titles:  []u8, // 正規化した題名を連結したもの (入力候補用)
	title_at: []Title_Ref,
}

Title_Ref :: struct {
	off, len: u32,
	ref:      Ref,
}

index_open :: proc(dir: string) -> ^Index {
	ix := new(Index)
	segs: [dynamic]Segment
	// 統合の途中で MANIFEST が古くなった場合は読み直す
	for attempt in 0 ..< 5 {
		complete := true
		for name in manifest_read(dir, context.temp_allocator) {
			if s, ok := segment_open(dir, name); ok {
				append(&segs, s)
			} else {
				complete = false
			}
		}
		if complete || attempt == 4 {
			break
		}
		for &s in segs {segment_close(&s)}
		clear(&segs)
		time.sleep(20 * time.Millisecond)
	}
	ix.segs = segs[:]

	seqs := make(map[u64]i64)
	defer delete(seqs)
	for &s, si in ix.segs {
		for &r, di in s.docs {
			h := url_hash(blob_str(&s, r.url_off, r.url_len))
			if old, ok := seqs[h]; ok && old >= r.seq {
				continue
			}
			seqs[h] = r.seq
			ix.by_url[h] = Ref{i32(si), i32(di)}
		}
	}
	total: u64
	for &s in ix.segs {
		s.alive = make([]bool, len(s.docs))
		s.norms = make([]f32, len(s.docs))
		s.rank = make([]f32, len(s.docs))
	}
	dead := make([dynamic]u64, context.temp_allocator)
	for h, r in ix.by_url {
		s := &ix.segs[r.seg]
		rec := &s.docs[r.doc]
		if rec.kind == .Deleted {
			append(&dead, h)
			continue
		}
		s.alive[r.doc] = true
		s.live += 1
		total += u64(rec.dl)
		if rec.kind == .Local {ix.local += 1} else {ix.web += 1}
	}
	for h in dead {delete_key(&ix.by_url, h)}
	ix.avg_len = max(1, f32(f64(total) / f64(max(1, ix.web + ix.local))))
	for &s in ix.segs {
		for &r, i in s.docs {
			s.norms[i] = BM25_K1 * (1 - BM25_B + BM25_B * f32(r.dl) / ix.avg_len)
		}
	}
	compute_rank(ix)
	collect_titles(ix)
	return ix
}

index_close :: proc(ix: ^Index) {
	for &s in ix.segs {segment_close(&s)}
	delete(ix.segs)
	delete(ix.by_url)
	delete(ix.titles)
	delete(ix.title_at)
	free(ix)
}

index_find_url :: proc(ix: ^Index, url: string) -> (Ref, bool) {
	return ix.by_url[url_hash(url)]
}

// 索引内のリンクだけで計算する PageRank。平均的な文書がおよそ 1 になる値で持つ。
@(private = "file")
compute_rank :: proc(ix: ^Index) {
	n := ix.web + ix.local
	if n == 0 {
		return
	}
	next := make([][]f32, len(ix.segs))
	defer delete(next)
	for &s, i in ix.segs {
		next[i] = make([]f32, len(s.docs))
		for alive, d in s.alive {
			s.rank[d] = 1 if alive else 0
		}
	}
	defer for x in next {delete(x)}

	DAMPING :: 0.85
	for _ in 0 ..< 20 {
		dangling: f64
		for &s, si in ix.segs {
			for alive, d in s.alive {
				if !alive {continue}
				out := s.docs[d]
				links := s.links[out.links_off:out.links_off + u64(out.links_len)]
				hits := 0
				for l in links {
					if r, ok := ix.by_url[l]; ok && r != (Ref{i32(si), i32(d)}) {hits += 1}
				}
				if hits == 0 {
					dangling += f64(s.rank[d])
					continue
				}
				share := s.rank[d] / f32(hits)
				for l in links {
					if r, ok := ix.by_url[l]; ok && r != (Ref{i32(si), i32(d)}) {next[r.seg][r.doc] += share}
				}
			}
		}
		spread := f32(dangling / f64(n))
		for &s, si in ix.segs {
			for alive, d in s.alive {
				if alive {
					s.rank[d] = (1 - DAMPING) + DAMPING * (next[si][d] + spread)
				}
				next[si][d] = 0
			}
		}
	}
	for &s in ix.segs {
		for alive, d in s.alive {
			// 順位を少し押し上げる係数にしておく (1.0 .. 1.5 程度)
			s.rank[d] = 1 + 0.12 * math.ln(1 + s.rank[d]) if alive else 0
		}
	}
}

@(private = "file")
collect_titles :: proc(ix: ^Index) {
	buf := make([dynamic]u8)
	at := make([dynamic]Title_Ref)
	tmp: [1024]u8
	for &s, si in ix.segs {
		for alive, d in s.alive {
			if !alive {continue}
			r := &s.docs[d]
			t := clip(blob_str(&s, r.title_off, r.title_len), 300)
			n := text.normalize_into(tmp[:], t)
			if n == 0 {continue}
			append(&at, Title_Ref{u32(len(buf)), u32(n), Ref{i32(si), i32(d)}})
			append(&buf, ..tmp[:n])
			append(&buf, 0)
		}
	}
	ix.titles = buf[:]
	ix.title_at = at[:]
}

data_dir :: proc() -> string {
	if d := os.get_env("SAGURI_DIR", context.allocator); d != "" {
		return d
	}
	if d := os.get_env("XDG_DATA_HOME", context.allocator); strings.has_prefix(d, "/") {
		return strings.concatenate({d, "/saguri"})
	}
	return strings.concatenate({os.get_env("HOME", context.temp_allocator), "/.local/share/saguri"})
}
