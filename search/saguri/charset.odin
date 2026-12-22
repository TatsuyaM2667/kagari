package saguri

import "core:c"
import "core:strings"
import "core:unicode/utf8"

// HTML や文書のバイト列を UTF-8 にする。hint は HTTP ヘッダーや meta の charset。
to_utf8 :: proc(data: []u8, hint: string, allocator := context.temp_allocator) -> string {
	if len(data) >= 3 && data[0] == 0xEF && data[1] == 0xBB && data[2] == 0xBF {
		return string(data[3:])
	}
	if len(data) >= 2 && data[0] == 0xFF && data[1] == 0xFE {
		return convert(data[2:], "UTF-16LE", allocator)
	}
	if len(data) >= 2 && data[0] == 0xFE && data[1] == 0xFF {
		return convert(data[2:], "UTF-16BE", allocator)
	}
	h := strings.to_lower(strings.trim(hint, " \"';"), context.temp_allocator)
	switch h {
	case "shift_jis", "shift-jis", "sjis", "x-sjis", "windows-31j", "ms_kanji", "cp932":
		return convert(data, "SHIFT_JIS", allocator)
	case "euc-jp", "x-euc-jp":
		return convert(data, "EUC-JP", allocator)
	case "iso-2022-jp":
		return convert(data, "ISO-2022-JP", allocator)
	case "euc-kr", "ks_c_5601-1987":
		return convert(data, "EUC-KR", allocator)
	case "gb2312", "gbk", "gb18030":
		return convert(data, "GB18030", allocator)
	case "big5":
		return convert(data, "BIG5", allocator)
	case "iso-8859-1", "latin1", "windows-1252":
		if !utf8.valid_string(string(data)) {
			return convert(data, "ISO-8859-1", allocator)
		}
	}
	if utf8.valid_string(string(data)) {
		return string(data)
	}
	if h == "utf-8" || h == "utf8" {
		return string(data) // 一部だけ壊れた UTF-8
	}
	// 申告なし。日本語の 2 方式で変換し、かなが多く取れた方を採る。
	sj := convert(data, "SHIFT_JIS", allocator)
	eu := convert(data, "EUC-JP", allocator)
	return sj if kana_score(sj) >= kana_score(eu) else eu
}

@(private = "file")
kana_score :: proc(s: string) -> (n: int) {
	for r in s {
		switch r {
		case 0x3041 ..= 0x3096, 0x30A1 ..= 0x30FC, 0x3001, 0x3002:
			n += 1
		case utf8.RUNE_ERROR:
			n -= 2
		}
	}
	return
}

@(private = "file")
convert :: proc(data: []u8, from: cstring, allocator := context.temp_allocator) -> string {
	cd := iconv_open("UTF-8", from)
	if uintptr(cd) == ~uintptr(0) {
		return string(data)
	}
	defer iconv_close(cd)
	out := make([]u8, len(data) * 4 + 16, allocator)
	src, left := raw_data(data), c.size_t(len(data))
	dst, room := raw_data(out), c.size_t(len(out))
	for left > 0 {
		if iconv(cd, &src, &left, &dst, &room) != ~c.size_t(0) {
			break
		}
		if left == 0 || room < 8 {
			break
		}
		// 変換できないバイトは U+FFFD にして 1 バイト進む
		dst[0], dst[1], dst[2] = 0xEF, 0xBF, 0xBD
		dst = dst[3:]
		room -= 3
		src = src[1:]
		left -= 1
	}
	return string(out[:len(out) - int(room)])
}
