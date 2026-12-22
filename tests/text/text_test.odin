package text_test

import "core:strings"
import "core:testing"

import "../../search/text"

@(private = "file")
terms :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	t := text.tokenizer_make(s)
	for tok in text.tokenizer_next(&t) {
		if strings.builder_len(b) > 0 {
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, tok.term)
	}
	return strings.to_string(b)
}

@(private = "file")
norm :: proc(s: string) -> string {
	buf := make([]u8, len(s) * 3 + 8, context.temp_allocator)
	return string(buf[:text.normalize_into(buf, s)])
}

@(test)
japanese_bigrams :: proc(t: ^testing.T) {
	testing.expect_value(t, terms("検索エンジン"), "検索 索え えん んじ じん ん")
	testing.expect_value(t, terms("猫"), "猫")
	testing.expect_value(t, terms("東京、大阪"), "東京 京 大阪 阪")
}

@(test)
width_and_kana_are_folded :: proc(t: ^testing.T) {
	testing.expect_value(t, norm("ＡＢＣ　１２３"), "abc 123")
	testing.expect_value(t, norm("ﾊﾞｸﾞ ﾊﾟﾝ ﾄﾞｱ ｳﾞ"), "ばぐ ぱん どあ ゔ")
	testing.expect_value(t, norm("か\u3099き ハ\u309A"), "がき ぱ")
	testing.expect_value(t, norm("ザジズゼゾダヂヅデド"), "ざじずぜぞだぢづでど")
	testing.expect_value(t, norm("Café  e\u0301\n\n"), "cafe e")
}

@(test)
all_half_kana :: proc(t: ^testing.T) {
	testing.expect_value(
		t,
		norm("ｦｧｨｩｪｫｬｭｮｯｰｱｲｳｴｵｶｷｸｹｺｻｼｽｾｿﾀﾁﾂﾃﾄﾅﾆﾇﾈﾉﾊﾋﾌﾍﾎﾏﾐﾑﾒﾓﾔﾕﾖﾗﾘﾙﾚﾛﾜﾝ"),
		"をぁぃぅぇぉゃゅょっーあいうえおかきくけこさしすせそたちつてとなにぬねのはひふへほまみむめもやゆよらりるれろわん",
	)
	testing.expect_value(t, norm("ｶﾞｷﾞｸﾞｹﾞｺﾞｻﾞｼﾞｽﾞｾﾞｿﾞﾀﾞﾁﾞﾂﾞﾃﾞﾄﾞﾊﾞﾋﾞﾌﾞﾍﾞﾎﾞ"), "がぎぐげござじずぜぞだぢづでどばびぶべぼ")
	testing.expect_value(t, norm("ﾅﾞ"), "な\uFF9E")
}

@(test)
english_words :: proc(t: ^testing.T) {
	testing.expect_value(t, terms("Browsers, queries & boxes"), "browser query box")
	testing.expect_value(t, terms("class status this"), "class status this")
	for pair in ([][2]string{{"cache", "caches"}, {"query", "queries"}, {"movie", "movies"}, {"box", "boxes"}, {"size", "sizes"}, {"class", "classes"}, {"file", "files"}}) {
		testing.expect_value(t, terms(pair[1]), terms(pair[0]))
	}
	testing.expect_value(t, terms("C++ と C# と Zig"), "c++ と c# と zig")
}

@(test)
offsets_point_into_source :: proc(t: ^testing.T) {
	s := "Zigで検索"
	tk := text.tokenizer_make(s)
	a, _ := text.tokenizer_next(&tk)
	testing.expect_value(t, s[a.start:a.end], "Zig")
	b, _ := text.tokenizer_next(&tk)
	testing.expect_value(t, s[b.start:b.end], "で検")
}

@(test)
broken_utf8_does_not_hang :: proc(t: ^testing.T) {
	raw := [?]u8{0xE3, 0x81, 'a', 0xFF, 0xFE, 0xE6, 0xA4}
	testing.expect_value(t, terms(string(raw[:])), "a")
}
