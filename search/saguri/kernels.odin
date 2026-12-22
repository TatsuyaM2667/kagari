package saguri

// asm/kernels_x86_64.S の束縛と、同じ仕様の移植版 (*_ref)。
// x86-64 以外では移植版を使う。kernels_test.odin が両者の一致を確かめる。

USE_ASM :: ODIN_ARCH == .amd64

when USE_ASM {
	@(default_calling_convention = "c")
	foreign _ {
		kgr_lower :: proc(dst, src: [^]u8, n: uint) ---
		kgr_find :: proc(hay: [^]u8, hay_len: uint, needle: [^]u8, needle_len: uint) -> int ---
		kgr_bm25 :: proc(scores, cover: [^]f32, docs, tfs: [^]u32, norms: [^]f32, n: uint, idf, k1p1: f32) ---
	}
}

ascii_lower :: proc(dst: []u8, src: string) {
	assert(len(dst) >= len(src))
	when USE_ASM {
		kgr_lower(raw_data(dst), raw_data(src), uint(len(src)))
	} else {
		ascii_lower_ref(dst, src)
	}
}

ascii_lower_ref :: proc(dst: []u8, src: string) {
	for i in 0 ..< len(src) {
		c := src[i]
		dst[i] = c + 32 if c >= 'A' && c <= 'Z' else c
	}
}

find :: proc(hay, needle: string) -> int {
	when USE_ASM {
		return kgr_find(raw_data(hay), uint(len(hay)), raw_data(needle), uint(len(needle)))
	} else {
		return find_ref(hay, needle)
	}
}

find_ref :: proc(hay, needle: string) -> int {
	for i := 0; i + len(needle) <= len(hay); i += 1 {
		if hay[i:i + len(needle)] == needle {
			return i
		}
	}
	return -1
}

// 1 つの語のポスティング列を、文書ごとの得点と被覆度に足し込む。
bm25_accumulate :: proc(scores, cover: []f32, docs, tfs: []u32, norms: []f32, idf, k1p1: f32) {
	assert(len(docs) == len(tfs) && len(scores) == len(norms) && len(cover) == len(norms))
	when USE_ASM {
		kgr_bm25(raw_data(scores), raw_data(cover), raw_data(docs), raw_data(tfs), raw_data(norms), uint(len(docs)), idf, k1p1)
	} else {
		bm25_ref(scores, cover, docs, tfs, norms, idf, k1p1)
	}
}

bm25_ref :: proc(scores, cover: []f32, docs, tfs: []u32, norms: []f32, idf, k1p1: f32) {
	w := idf * k1p1
	for d, i in docs {
		tf := f32(tfs[i])
		scores[d] += w * tf / (tf + norms[d])
		cover[d] += idf
	}
}
