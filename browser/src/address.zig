//! アドレスバーの入力を URL か検索語に分ける。
const std = @import("std");

pub const Kind = enum { url, https_host, http_host, path, search };

pub fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

const schemes = [_][]const u8{ "http://", "https://", "file://", "kagari://", "about:", "data:", "view-source:" };

pub fn classify(input: []const u8) Kind {
    const s = trim(input);
    if (s.len == 0 or s[0] == '?') return .search;
    for (schemes) |p| if (std.ascii.startsWithIgnoreCase(s, p)) return .url;
    if (std.mem.indexOfAny(u8, s, " \t\n") != null) return .search;
    if (std.mem.indexOf(u8, s, "\u{3000}") != null) return .search;
    if (s[0] == '/') return .path;

    const host_end = std.mem.indexOfAny(u8, s, "/?#") orelse s.len;
    var name = s[0..host_end];
    if (std.mem.lastIndexOfScalar(u8, name, ':')) |i| {
        const port = name[i + 1 ..];
        if (port.len == 0 or port.len > 5) return .search;
        for (port) |c| if (!std.ascii.isDigit(c)) return .search;
        name = name[0..i];
        if (name.len == 0) return .search;
    }
    if (std.ascii.eqlIgnoreCase(name, "localhost")) return .http_host;
    if (isIpv4(name)) return .http_host;

    // 「example.com」「日本語.jp」は URL、「3.14」「fn main()」「a..b」は検索語
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return .search;
    const tld = name[dot + 1 ..];
    if (dot == 0 or tld.len < 2) return .search;
    if (std.mem.indexOf(u8, name, "..") != null) return .search;
    for (tld) |c| if (!std.ascii.isAlphabetic(c) and !(std.mem.startsWith(u8, tld, "xn--"))) return .search;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.' and c != '_' and c < 0x80) return .search;
    }
    return .https_host;
}

fn isIpv4(s: []const u8) bool {
    var it = std.mem.splitScalar(u8, s, '.');
    var n: usize = 0;
    while (it.next()) |part| : (n += 1) {
        const v = std.fmt.parseInt(u16, part, 10) catch return false;
        if (v > 255) return false;
    }
    return n == 4;
}

pub const home = "kagari://app/";
/// メニューで選べる検索先。先頭のものが初めの設定。url の後ろに検索語を付ける。
pub const engines = [_]struct { id: [:0]const u8, title: [:0]const u8, url: []const u8 }{
    .{ .id = "ddg-lite", .title = "DuckDuckGo Lite（軽い）", .url = "https://lite.duckduckgo.com/lite/?q=" },
    .{ .id = "ddg", .title = "DuckDuckGo", .url = "https://duckduckgo.com/?q=" },
    .{ .id = "google", .title = "Google", .url = "https://www.google.com/search?q=" },
    .{ .id = "bing", .title = "Bing", .url = "https://www.bing.com/search?q=" },
    .{ .id = "startpage", .title = "Startpage", .url = "https://www.startpage.com/sp/search?query=" },
    .{ .id = "wikipedia", .title = "Wikipedia", .url = "https://ja.wikipedia.org/w/index.php?search=" },
};
pub var search: []const u8 = engines[0].url;

pub fn isWeb(uri: []const u8) bool {
    return std.mem.startsWith(u8, uri, "http://") or std.mem.startsWith(u8, uri, "https://");
}

pub fn host(uri: []const u8) []const u8 {
    const i = std.mem.indexOf(u8, uri, "://") orelse return "";
    const rest = uri[i + 3 ..];
    return rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
}

test classify {
    const t = std.testing;
    const cases = [_]struct { []const u8, Kind }{
        .{ "https://example.com", .url },     .{ "HTTP://Example.com", .url },
        .{ "example.com", .https_host },      .{ "example.com/a b", .search },
        .{ "example.com:8080/x", .https_host }, .{ "localhost:3000", .http_host },
        .{ "192.168.0.1", .http_host },       .{ "3.14", .search },
        .{ "日本語.jp", .https_host },        .{ "検索エンジン", .search },
        .{ "Zig　入門", .search },            .{ "/etc/hosts", .path },
        .{ "?example.com", .search },         .{ "a..com", .search },
        .{ "site:example.com", .search },     .{ "javascript:alert(1)", .search },
        .{ "", .search },                     .{ "foo(bar).baz", .search },
        .{ ":80", .search },                  .{ "about:blank", .url },
    };
    for (cases) |c| t.expectEqual(c[1], classify(c[0])) catch |e| {
        std.debug.print("入力: {s}\n", .{c[0]});
        return e;
    };
}

test host {
    try std.testing.expectEqualStrings("example.com:81", host("http://example.com:81/a?b"));
    try std.testing.expectEqualStrings("", host("about:blank"));
}
