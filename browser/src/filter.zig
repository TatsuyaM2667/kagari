//! 広告ブロック一覧 (Adblock Plus 形式) を WebKit の Content Blocker JSON に変換する。
//!
//! 対応する書式:
//!   ||host^  ||host/path  |https://...  部分文字列  *  ^
//!   $third-party, ~third-party, script, image, stylesheet, font, media,
//!   xmlhttprequest, subdocument, popup, domain=a|b
//!   @@ による例外、##セレクター、host##セレクター
//! 表せない規則は黙って誤訳せず、読み飛ばして数だけ数える。
const std = @import("std");

const A = std.mem.Allocator;
const Out = std.ArrayList(u8);

/// WebKit が 1 つの一覧で受け付ける規則数の上限。
pub const max_rules = 150_000;

pub const Result = struct { json: []u8, rules: usize, skipped: usize };

pub fn convert(a: A, sources: []const []const u8) A.Error!Result {
    var blocks: Out = .empty;
    defer blocks.deinit(a);
    var hides: Out = .empty;
    defer hides.deinit(a);
    var allows: Out = .empty;
    defer allows.deinit(a);
    var rules: usize = 0;
    var skipped: usize = 0;
    for (sources) |src| {
        var it = std.mem.splitScalar(u8, src, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '!' or line[0] == '[') continue;
            const out = if (std.mem.startsWith(u8, line, "@@")) &allows else if (std.mem.indexOf(u8, line, "##") != null) &hides else &blocks;
            const mark = out.items.len;
            if (rules < max_rules and try rule(a, out, line)) {
                rules += 1;
            } else {
                out.shrinkRetainingCapacity(mark);
                skipped += 1;
            }
        }
    }
    // 例外は、それより前の規則だけを打ち消すので最後に置く
    var json: Out = .empty;
    errdefer json.deinit(a);
    try json.append(a, '[');
    for ([_]*Out{ &blocks, &hides, &allows }) |part| try json.appendSlice(a, part.items);
    if (json.items.len > 1) _ = json.pop(); // 最後のカンマ
    try json.append(a, ']');
    return .{ .json = try json.toOwnedSlice(a), .rules = rules, .skipped = skipped };
}

fn rule(a: A, out: *Out, full: []const u8) A.Error!bool {
    for (full) |c| if (c >= 0x80 or c < 0x20) return false;
    for ([_][]const u8{ "#@#", "#?#", "#$#", "#%#", "#@?#", "##+js", "##^" }) |x| {
        if (std.mem.indexOf(u8, full, x) != null) return false;
    }
    if (std.mem.indexOf(u8, full, "##")) |i| return cosmetic(a, out, full[0..i], full[i + 2 ..]);

    var line = full;
    const allow = std.mem.startsWith(u8, line, "@@");
    if (allow) line = line[2..];
    var pattern = line;
    var options: []const u8 = "";
    if (std.mem.lastIndexOfScalar(u8, line, '$')) |i| {
        pattern = line[0..i];
        options = line[i + 1 ..];
    }
    if (pattern.len < 3) return false; // 広すぎる規則はページ全体を壊す
    if (pattern[0] == '/' and pattern[pattern.len - 1] == '/') return false; // 正規表現

    try out.appendSlice(a, "{\"trigger\":{\"url-filter\":\"");
    if (!try urlFilter(a, out, pattern)) return false;
    try out.append(a, '"');

    var types: Out = .empty;
    defer types.deinit(a);
    var opts = std.mem.splitScalar(u8, options, ',');
    while (opts.next()) |o| {
        if (o.len == 0) continue;
        if (std.mem.eql(u8, o, "third-party") or std.mem.eql(u8, o, "3p")) {
            try out.appendSlice(a, ",\"load-type\":[\"third-party\"]");
        } else if (std.mem.eql(u8, o, "~third-party") or std.mem.eql(u8, o, "1p")) {
            try out.appendSlice(a, ",\"load-type\":[\"first-party\"]");
        } else if (std.mem.startsWith(u8, o, "domain=")) {
            if (!try domains(a, out, o[7..], '|')) return false;
        } else if (resourceType(o)) |t| {
            if (types.items.len > 0) try types.append(a, ',');
            try types.append(a, '"');
            try types.appendSlice(a, t);
            try types.append(a, '"');
        } else return false;
    }
    // 種類の指定がない規則も、ページ本体への移動 (top-document) は止めない
    try out.appendSlice(a, ",\"resource-type\":[");
    try out.appendSlice(a, if (types.items.len > 0) types.items else subresources);
    try out.append(a, ']');
    try out.appendSlice(a, if (allow)
        "},\"action\":{\"type\":\"ignore-previous-rules\"}},"
    else
        "},\"action\":{\"type\":\"block\"}},");
    return true;
}

const subresources =
    \\"image","style-sheet","script","font","media","svg-document","raw","child-document"
;

fn resourceType(o: []const u8) ?[]const u8 {
    const map = [_][2][]const u8{
        .{ "script", "script" },           .{ "image", "image" },
        .{ "stylesheet", "style-sheet" },  .{ "font", "font" },
        .{ "media", "media" },             .{ "xmlhttprequest", "fetch" },
        .{ "subdocument", "child-document" },    .{ "popup", "popup" },
        .{ "websocket", "websocket" },     .{ "ping", "ping" },
    };
    for (map) |m| if (std.mem.eql(u8, m[0], o)) return m[1];
    return null;
}

fn domains(a: A, out: *Out, list: []const u8, sep: u8) A.Error!bool {
    if (list.len == 0) return false;
    // WebKit は「だけ」と「以外」を 1 つの規則に混ぜられない
    const negative = list[0] == '~';
    try out.appendSlice(a, if (negative) ",\"unless-domain\":[" else ",\"if-domain\":[");
    var it = std.mem.splitScalar(u8, list, sep);
    var first = true;
    while (it.next()) |raw| {
        const neg = raw.len > 0 and raw[0] == '~';
        if (neg != negative) return false;
        const d = if (neg) raw[1..] else raw;
        if (d.len == 0) return false;
        for (d) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') return false;
        try out.appendSlice(a, if (first) "\"*" else ",\"*");
        for (d) |c| try out.append(a, std.ascii.toLower(c));
        try out.append(a, '"');
        first = false;
    }
    try out.append(a, ']');
    return true;
}

fn urlFilter(a: A, out: *Out, pattern: []const u8) A.Error!bool {
    var p = pattern;
    var anchored_end = false;
    if (p[p.len - 1] == '|') {
        anchored_end = true;
        p = p[0 .. p.len - 1];
    }
    if (std.mem.startsWith(u8, p, "||")) {
        p = p[2..];
        if (p.len == 0 or !(std.ascii.isAlphanumeric(p[0]))) return false;
        try out.appendSlice(a, "^[^:]+://+([^:/]+\\\\.)?");
    } else if (p.len > 0 and p[0] == '|') {
        p = p[1..];
        try out.append(a, '^');
    }
    while (p.len > 0 and p[p.len - 1] == '*') p = p[0 .. p.len - 1];
    if (p.len == 0) return false;
    for (p, 0..) |c, i| switch (c) {
        '*' => try out.appendSlice(a, ".*"),
        // 「^」は区切り文字か URL の終わり。WebKit の正規表現には選択がないので、
        // 末尾では「区切り文字 1 つ」とみなす。ホスト名の後には必ず / か : が続く
        '^' => try out.appendSlice(a, "[^a-zA-Z0-9_.%-]"),
        '.', '+', '?', '$', '{', '}', '(', ')', '[', ']', '|', '\\' => {
            if (c == '|' and i != 0) return false;
            try out.appendSlice(a, "\\\\");
            if (c == '\\') try out.append(a, '\\');
            try out.append(a, c);
        },
        '"' => return false,
        else => try out.append(a, c),
    };
    if (anchored_end) try out.append(a, '$');
    return true;
}

fn cosmetic(a: A, out: *Out, hosts: []const u8, selector: []const u8) A.Error!bool {
    if (selector.len == 0) return false;
    // uBlock や ABP の独自拡張。普通の CSS ではない
    for ([_][]const u8{ ":has-text", ":-abp", ":matches-", ":upward", ":xpath", ":style(", ":remove", ":contains", ":min-text", ":watch-", ":others", "{" }) |x| {
        if (std.mem.indexOf(u8, selector, x) != null) return false;
    }
    try out.appendSlice(a, "{\"trigger\":{\"url-filter\":\".*\"");
    if (hosts.len > 0 and !try domains(a, out, hosts, ',')) return false;
    try out.appendSlice(a, "},\"action\":{\"type\":\"css-display-none\",\"selector\":\"");
    for (selector) |c| {
        if (c == '"' or c == '\\') try out.append(a, '\\');
        try out.append(a, c);
    }
    try out.appendSlice(a, "\"}},");
    return true;
}

fn expectConvert(src: []const u8, want: []const u8, skipped: usize) !void {
    const t = std.testing;
    const r = try convert(t.allocator, &.{src});
    defer t.allocator.free(r.json);
    try t.expectEqualStrings(want, r.json);
    try t.expectEqual(skipped, r.skipped);
}

test convert {
    try expectConvert("! 注釈\n[Adblock Plus 2.0]\n\n", "[]", 0);
    try expectConvert(
        "||ads.example^$third-party,script",
        \\[{"trigger":{"url-filter":"^[^:]+://+([^:/]+\\.)?ads\\.example[^a-zA-Z0-9_.%-]","load-type":["third-party"],"resource-type":["script"]},"action":{"type":"block"}}]
    , 0);
    try expectConvert(
        "@@||ok.example/a?b\n/banner/*/ad.\nsite.example##.ad[data-x=\"1\"]",
        \\[{"trigger":{"url-filter":"/banner/.*/ad\\.","resource-type":["image","style-sheet","script","font","media","svg-document","raw","child-document"]},"action":{"type":"block"}},{"trigger":{"url-filter":".*","if-domain":["*site.example"]},"action":{"type":"css-display-none","selector":".ad[data-x=\"1\"]"}},{"trigger":{"url-filter":"^[^:]+://+([^:/]+\\.)?ok\\.example/a\\?b","resource-type":["image","style-sheet","script","font","media","svg-document","raw","child-document"]},"action":{"type":"ignore-previous-rules"}}]
    , 0);
    // 表せないもの
    try expectConvert("/ads[0-9]+/\n||x.example^$redirect=noop\na##b:has-text(x)\na.example#@#.ad\nx\n||a.example^$domain=a.b|~c.d", "[]", 6);
}

test "出力は常に正しい JSON になる" {
    const t = std.testing;
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    const alphabet = "||^*$@#/\\\".,=~ad-bx[]{}()+?:domainscript,third-party";
    for (0..3000) |_| {
        var line: [40]u8 = undefined;
        const n = r.uintLessThan(usize, line.len);
        for (line[0..n]) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        const res = try convert(t.allocator, &.{ line[0..n], "||ok.example^" });
        defer t.allocator.free(res.json);
        const v = std.json.parseFromSlice(std.json.Value, t.allocator, res.json, .{}) catch |e| {
            std.debug.print("入力 {s}\n出力 {s}\n", .{ line[0..n], res.json });
            return e;
        };
        v.deinit();
    }
}
