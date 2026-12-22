package saguri

import "core:strconv"
import "core:strings"

Rule :: struct {
	pattern: string,
	allow:   bool,
}

Robots :: struct {
	rules:     []Rule,
	delay:     f64, // 秒。指定がなければ 0
	deny_all:  bool,
}

// RFC 9309 に沿って読む。saguri 向けの指定があればそれを、なければ "*" を使う。
parse_robots :: proc(src: string, allocator := context.allocator) -> (r: Robots) {
	own := make([dynamic]Rule, allocator)
	any_ := make([dynamic]Rule, allocator)
	own_delay, any_delay: f64
	has_own := false
	for_own, for_any, in_rules := false, false, false
	rest := src
	for line in strings.split_lines_iterator(&rest) {
		l := line
		if i := strings.index_byte(l, '#'); i >= 0 {l = l[:i]}
		colon := strings.index_byte(l, ':')
		if colon < 0 {continue}
		key := strings.to_lower(strings.trim_space(l[:colon]), context.temp_allocator)
		val := strings.trim_space(l[colon + 1:])
		switch key {
		case "user-agent":
			if in_rules {
				for_own, for_any, in_rules = false, false, false
			}
			agent := strings.to_lower(val, context.temp_allocator)
			if agent == "*" {
				for_any = true
			} else if agent == "saguri" || strings.has_prefix(agent, "saguri/") {
				for_own, has_own = true, true
			}
		case "allow", "disallow":
			in_rules = true
			if val == "" {continue}
			rule := Rule{strings.clone(val, allocator), key == "allow"}
			if for_own {append(&own, rule)}
			if for_any {append(&any_, rule)}
		case "crawl-delay":
			in_rules = true
			if d, ok := strconv.parse_f64(val); ok && d > 0 {
				if for_own {own_delay = d}
				if for_any {any_delay = d}
			}
		}
	}
	if has_own {
		return {rules = own[:], delay = min(own_delay, 30)}
	}
	return {rules = any_[:], delay = min(any_delay, 30)}
}

// 最も長く一致した規則に従う。同じ長さなら許可を優先する。
robots_allows :: proc(r: Robots, target: string) -> bool {
	if r.deny_all {
		return false
	}
	best := -1
	allow := true
	for rule in r.rules {
		if len(rule.pattern) < best || !robots_match(rule.pattern, target) {continue}
		if len(rule.pattern) > best {
			best, allow = len(rule.pattern), rule.allow
		} else {
			allow |= rule.allow
		}
	}
	return allow
}

@(private = "file")
robots_match :: proc(pattern, s: string) -> bool {
	p := pattern
	anchored := strings.has_suffix(p, "$")
	if anchored {p = p[:len(p) - 1]}
	// '*' を任意の文字列とみなす貪欲な照合
	pi, si, star, mark := 0, 0, -1, 0
	for {
		if pi == len(p) {
			if !anchored || si == len(s) {return true}
		} else if p[pi] == '*' {
			star, mark = pi, si
			pi += 1
			continue
		} else if si < len(s) && p[pi] == s[si] {
			pi += 1
			si += 1
			continue
		}
		if star < 0 || mark >= len(s) {return false}
		mark += 1
		pi, si = star + 1, mark
	}
}
