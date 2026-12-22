// 検索用のテキスト正規化とトークン分割。
//
// saguri 本体 (ネイティブ) と検索画面 (wasm) の両方がこのパッケージを使う。
// 索引と画面の強調表示が同じ規則になるよう、規則はここだけに置く。
package text

import "core:unicode"
import "core:unicode/utf8"

MAX_WORD :: 64

// 正規化した 1 文字と、元の文字列でのバイト範囲。
Norm_Iter :: struct {
	s:   string,
	pos: int,
}

// 半角カナ U+FF66..U+FF9D に対応する全角カナ。
@(private, rodata)
HALF_KANA := [56]u16{
	0x30F2, 0x30A1, 0x30A3, 0x30A5, 0x30A7, 0x30A9, 0x30E3, 0x30E5, 0x30E7, 0x30C3, 0x30FC, 0x30A2,
	0x30A4, 0x30A6, 0x30A8, 0x30AA, 0x30AB, 0x30AD, 0x30AF, 0x30B1, 0x30B3, 0x30B5, 0x30B7, 0x30B9,
	0x30BB, 0x30BD, 0x30BF, 0x30C1, 0x30C4, 0x30C6, 0x30C8, 0x30CA, 0x30CB, 0x30CC, 0x30CD, 0x30CE,
	0x30CF, 0x30D2, 0x30D5, 0x30D8, 0x30DB, 0x30DE, 0x30DF, 0x30E0, 0x30E1, 0x30E2, 0x30E4, 0x30E6,
	0x30E8, 0x30E9, 0x30EA, 0x30EB, 0x30EC, 0x30ED, 0x30EF, 0x30F3,
}

// U+00C0..U+00FF の基本字。0 は変換しない文字。
@(private, rodata)
LATIN1_BASE := [64]u8{
	'a', 'a', 'a', 'a', 'a', 'a', 0, 'c', 'e', 'e', 'e', 'e', 'i', 'i', 'i', 'i',
	0, 'n', 'o', 'o', 'o', 'o', 'o', 0, 'o', 'u', 'u', 'u', 'u', 'y', 0, 0,
	'a', 'a', 'a', 'a', 'a', 'a', 0, 'c', 'e', 'e', 'e', 'e', 'i', 'i', 'i', 'i',
	0, 'n', 'o', 'o', 'o', 'o', 'o', 0, 'o', 'u', 'u', 'u', 'u', 'y', 0, 'y',
}

@(private)
voiced :: proc(r: rune) -> rune {
	switch r {
	case 'ウ':
		return 'ヴ'
	case 'カ' ..= 'ト':
		// カ..チ は奇数、ツ..ト は偶数が清音
		if r <= 'チ' {
			return r + 1 if (u32(r) & 1) == 1 else r
		}
		return r + 1 if r == 'ツ' || r == 'テ' || r == 'ト' else r
	case 'ハ', 'ヒ', 'フ', 'ヘ', 'ホ':
		return r + 1
	case 'う':
		return 'ゔ'
	case 'か' ..= 'と':
		if r <= 'ち' {
			return r + 1 if (u32(r) & 1) == 1 else r
		}
		return r + 1 if r == 'つ' || r == 'て' || r == 'と' else r
	case 'は', 'ひ', 'ふ', 'へ', 'ほ':
		return r + 1
	}
	return r
}

@(private)
semi_voiced :: proc(r: rune) -> rune {
	switch r {
	case 'ハ', 'ヒ', 'フ', 'ヘ', 'ホ', 'は', 'ひ', 'ふ', 'へ', 'ほ':
		return r + 2
	}
	return r
}

// 次の文字を正規化して返す。
//   全角英数 -> 半角 / 半角カナ -> 全角 / カタカナ -> ひらがな / 大文字 -> 小文字
//   ラテン文字のアクセント -> 除去 / 濁点の合成 (NFD のファイル名など)
norm_next :: proc(it: ^Norm_Iter) -> (r: rune, start, end: int, ok: bool) {
	for it.pos < len(it.s) {
		start = it.pos
		b := it.s[it.pos]
		if b < 0x80 {
			it.pos += 1
			r = rune(b)
			if 'A' <= r && r <= 'Z' {
				r += 32
			}
			return r, start, it.pos, true
		}
		w: int
		r, w = decode(it.s[it.pos:])
		it.pos += w

		switch r {
		case 0xFF01 ..= 0xFF5E:
			r -= 0xFEE0
			if 'A' <= r && r <= 'Z' {
				r += 32
			}
			return r, start, it.pos, true
		case 0x3000, 0x00A0:
			return ' ', start, it.pos, true
		case 0x0300 ..= 0x036F, 0x200B, 0x00AD, 0xFEFF:
			continue // 結合記号・不可視文字は読み飛ばす
		case 0xFF66 ..= 0xFF9D:
			r = rune(HALF_KANA[r - 0xFF66])
		case 0x00C0 ..= 0x00FF:
			if base := LATIN1_BASE[r - 0x00C0]; base != 0 {
				return rune(base), start, it.pos, true
			}
			return unicode.to_lower(r), start, it.pos, true
		}

		if 0x3040 <= r && r <= 0x30FF {
			// 後ろに続く濁点・半濁点をまとめる
			if it.pos < len(it.s) {
				m, mw := decode(it.s[it.pos:])
				c := r
				if m == 0xFF9E || m == 0x3099 {
					c = voiced(r)
				} else if m == 0xFF9F || m == 0x309A {
					c = semi_voiced(r)
				}
				if c != r {
					r = c
					it.pos += mw
				}
			}
			if 0x30A1 <= r && r <= 0x30F6 {
				r -= 0x60
			}
			return r, start, it.pos, true
		}
		if r < 0x3000 {
			r = unicode.to_lower(r)
		}
		return r, start, it.pos, true
	}
	return 0, it.pos, it.pos, false
}

@(private)
decode :: proc(s: string) -> (rune, int) {
	r, w := utf8.decode_rune_in_string(s)
	return r, max(w, 1)
}

Class :: enum u8 {
	Other,
	Word,
	Cjk,
}

classify :: proc(r: rune) -> Class {
	switch r {
	case '0' ..= '9', 'a' ..= 'z', 'A' ..= 'Z':
		return .Word
	case 0 ..= 0x7F:
		return .Other
	case 0x3041 ..= 0x3096, 0x30A1 ..= 0x30FA, 0x30FC, 0x3005 ..= 0x3007,
	     0x3400 ..= 0x4DBF, 0x4E00 ..= 0x9FFF, 0xF900 ..= 0xFAFF,
	     0x20000 ..= 0x3FFFF, 0xAC00 ..= 0xD7A3:
		return .Cjk
	case utf8.RUNE_ERROR:
		return .Other
	}
	if r >= 0xAA && (unicode.is_letter(r) || unicode.is_number(r)) {
		return .Word
	}
	return .Other
}

Token_Kind :: enum u8 {
	Word,   // 欧文の単語・数字
	Bigram, // 日中韓文字の連続 2 文字
	Tail,   // 日中韓文字の並びの最後の 1 文字
}

Token :: struct {
	term:       string, // 次に tokenizer_next を呼ぶまで有効
	start, end: int,    // 元の文字列でのバイト範囲
	kind:       Token_Kind,
	run_len:    int,    // Tail のとき、並び全体の文字数
}

// 日本語は辞書を使わず 2 文字ずつに区切る。並びの末尾だけは 1 文字でも出すので、
// 「猫」のような 1 文字検索は「猫で始まる語」の前方一致で漏れなく拾える。
Tokenizer :: struct {
	it:          Norm_Iter,
	prev:        rune, // 直前の日中韓文字
	prev_start:  int,
	prev_end:    int,
	run:         int,
	buf:         [MAX_WORD + 8]u8,
}

tokenizer_make :: proc(s: string) -> Tokenizer {
	return Tokenizer{it = {s = s}}
}

tokenizer_next :: proc(t: ^Tokenizer) -> (tok: Token, ok: bool) {
	for {
		save := t.it.pos
		r, start, end, more := norm_next(&t.it)
		class := classify(r) if more else Class.Other

		if class == .Cjk {
			had := t.run > 0
			p, ps := t.prev, t.prev_start
			t.prev, t.prev_start, t.prev_end = r, start, end
			t.run += 1
			if had {
				n := put_rune(t.buf[:], 0, p)
				n = put_rune(t.buf[:], n, r)
				return Token{string(t.buf[:n]), ps, end, .Bigram, 0}, true
			}
			continue
		}
		if t.run > 0 {
			// 並びが終わった。読みかけの文字は次回に回す。
			t.it.pos = save
			n := put_rune(t.buf[:], 0, t.prev)
			tok = Token{string(t.buf[:n]), t.prev_start, t.prev_end, .Tail, t.run}
			t.run = 0
			return tok, true
		}
		if !more {
			return {}, false
		}
		if class != .Word {
			continue
		}

		n := put_rune(t.buf[:], 0, r)
		last := end
		for {
			save = t.it.pos
			r2, _, e2, more2 := norm_next(&t.it)
			if !more2 {
				break
			}
			if classify(r2) != .Word {
				t.it.pos = save
				break
			}
			if n + 4 <= MAX_WORD {
				n = put_rune(t.buf[:], n, r2)
			}
			last = e2
		}
		// C++ / C# / F# は記号まで含めて 1 語にする
		rest := t.it.s[t.it.pos:]
		if len(rest) >= 2 && rest[0] == '+' && rest[1] == '+' {
			t.buf[n] = '+'
			t.buf[n + 1] = '+'
			n += 2
			t.it.pos += 2
			last = t.it.pos
		} else if n == 1 && len(rest) >= 1 && rest[0] == '#' {
			t.buf[n] = '#'
			n += 1
			t.it.pos += 1
			last = t.it.pos
		} else {
			n = stem(t.buf[:n])
		}
		return Token{string(t.buf[:n]), start, last, .Word, 0}, true
	}
}

// 英語の単数形と複数形を同じ形に揃える控えめな語幹処理。戻り値は新しい長さ。
//   queries, query -> query / caches, cache -> cach / boxes, box -> box
@(private)
stem :: proc(w: []u8) -> int {
	n := len(w)
	if n < 4 {
		return n
	}
	for c in w {
		if c < 'a' || c > 'z' {
			return n
		}
	}
	if w[n - 1] == 's' {
		p := w[n - 2]
		if p == 's' || p == 'u' || p == 'i' {
			return n
		}
		n -= 1
	}
	if n < 4 || w[n - 1] != 'e' {
		return n
	}
	switch w[n - 2] {
	case 'i':
		if n > 4 {
			w[n - 2] = 'y'
			return n - 1
		}
	case 'x', 'z':
		return n - 1
	case 's':
		if w[n - 3] == 's' {
			return n - 1
		}
	case 'h':
		if w[n - 3] == 'c' || w[n - 3] == 's' {
			return n - 1
		}
	}
	return n
}

put_rune :: proc(buf: []u8, at: int, r: rune) -> int {
	b, w := utf8.encode_rune(r)
	if at + w > len(buf) {
		return at
	}
	for i in 0 ..< w {
		buf[at + i] = b[i]
	}
	return at + w
}

// 句の照合用。文字を正規化し、空白の連続は 1 つにまとめる。
// 出力は入力の 3 倍を超えない。書いた長さを返す。
normalize_into :: proc(dst: []u8, s: string) -> int {
	it := Norm_Iter{s = s}
	n := 0
	space := true
	for {
		r, _, _, ok := norm_next(&it)
		if !ok {
			break
		}
		if r == ' ' || r == '\n' || r == '\t' || r == '\r' {
			if !space {
				n = put_rune(dst, n, ' ')
			}
			space = true
			continue
		}
		space = false
		n = put_rune(dst, n, r)
	}
	if n > 0 && dst[n - 1] == ' ' {
		n -= 1
	}
	return n
}
