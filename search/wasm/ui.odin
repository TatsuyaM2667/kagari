// 検索画面で動く WebAssembly モジュール。
//
// JavaScript は input_ptr に UTF-8 を書き、set_query で検索語を渡す。以後 highlight を呼ぶと、
// 一致した範囲が (開始, 終了) のバイト位置の組として spans_ptr に並ぶ。
// メモリはすべて固定領域で、確保は行わない。
package ui

import "base:runtime"

import "../text"

INPUT_CAP :: 256 * 1024
MAX_SPANS :: 16 * 1024
MAX_TERMS :: 64

@(private) input: [INPUT_CAP]u8
@(private) spans: [MAX_SPANS][2]u32

Term :: struct {
	buf:    [text.MAX_WORD + 8]u8,
	len:    int,
	prefix: bool,
}

@(private) terms: [MAX_TERMS]Term
@(private) term_count: int

@(export)
input_ptr :: proc "c" () -> rawptr {return &input}

@(export)
input_cap :: proc "c" () -> i32 {return INPUT_CAP}

@(export)
spans_ptr :: proc "c" () -> rawptr {return &spans}

@(private)
skip_space :: proc(s: string, i: int) -> int {
	i := i
	for i < len(s) && s[i] == ' ' {i += 1}
	return i
}

// 除外語 (-語) と site: などの指定は強調しない。
@(export)
set_query :: proc "c" (n: i32) {
	context = runtime.default_context()
	term_count = 0
	s := string(input[:clamp(int(n), 0, INPUT_CAP)])
	for i := skip_space(s, 0); i < len(s); i = skip_space(s, i) {
		neg := s[i] == '-'
		if neg {i += 1}
		stop: u8 = ' '
		if i < len(s) && s[i] == '"' {
			stop = '"'
			i += 1
		}
		a := i
		for i < len(s) && s[i] != stop {i += 1}
		part := s[a:i]
		if stop == '"' && i < len(s) {i += 1}
		if neg || (stop == ' ' && is_filter(part)) {continue}

		tk := text.tokenizer_make(part)
		for tok in text.tokenizer_next(&tk) {
			if tok.kind == .Tail && tok.run_len > 1 {continue}
			if term_count == MAX_TERMS {return}
			t := &terms[term_count]
			t.len = copy(t.buf[:], tok.term)
			t.prefix = tok.kind == .Tail
			term_count += 1
		}
	}
}

@(private)
is_filter :: proc(s: string) -> bool {
	return (len(s) >= 5 && s[:5] == "site:") || s == "type:web" || s == "type:local"
}

@(export)
highlight :: proc "c" (n: i32) -> i32 {
	context = runtime.default_context()
	count := 0
	tk := text.tokenizer_make(string(input[:clamp(int(n), 0, INPUT_CAP)]))
	scan: for tok in text.tokenizer_next(&tk) {
		for &t in terms[:term_count] {
			term := string(t.buf[:t.len])
			end := tok.end
			if t.prefix {
				// 1 文字の検索語。2 文字組の先頭に一致したら、その 1 文字だけを光らせる
				if len(tok.term) < t.len || tok.term[:t.len] != term {continue}
				if tok.kind == .Bigram {
					it := text.Norm_Iter{s = string(input[:n]), pos = tok.start}
					_, _, end, _ = text.norm_next(&it)
				}
			} else if tok.term != term {
				continue
			}
			if count > 0 && u32(tok.start) <= spans[count - 1][1] {
				spans[count - 1][1] = max(spans[count - 1][1], u32(end))
			} else {
				if count == MAX_SPANS {break scan}
				spans[count] = {u32(tok.start), u32(end)}
				count += 1
			}
			break
		}
	}
	return i32(count)
}
