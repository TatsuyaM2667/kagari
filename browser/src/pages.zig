//! kagari:// で表示する履歴・ブックマーク・エラーの画面。
const std = @import("std");
const A = std.mem.Allocator;

const kernels = @import("kernels.zig");
const Store = @import("store.zig").Store;

const Out = std.ArrayList(u8);

const style =
    \\:root{color-scheme:light dark;--p:#fbfaf6;--i:#1d2624;--s:#5b6764;--l:#dcdad0;--a:#0d5c54;--f:#fff}
    \\@media(prefers-color-scheme:dark){:root{--p:#131917;--i:#e5e8e3;--s:#9ba8a3;--l:#2d3733;--a:#7fd0c3;--f:#1b2320}}
    \\*{box-sizing:border-box}body{margin:0 auto;max-width:820px;padding:32px 20px 60px;background:var(--p);color:var(--i);
    \\font:16px/1.7 "Noto Sans CJK JP","Noto Sans JP",system-ui,sans-serif;overflow-wrap:anywhere}
    \\h1{font-size:26px;line-height:1.4;margin:0 0 16px}h2{font-size:15px;color:var(--s);margin:28px 0 4px;border-bottom:1px solid var(--l)}
    \\a{color:var(--a)}form{display:flex;gap:8px;margin:0 0 20px}input{flex:1;min-width:0;font:inherit;color:inherit;background:var(--f);
    \\border:1px solid var(--s);border-radius:8px;padding:6px 12px}button{font:inherit;padding:6px 18px;border-radius:8px;border:1px solid var(--s);background:var(--f);color:inherit}
    \\ul{list-style:none;margin:0;padding:0}li{padding:7px 0}li a{text-decoration:none}li a:hover{text-decoration:underline}
    \\li span{display:block;font-size:13px;color:var(--s);line-height:1.5}time{float:right;font-size:13px;color:var(--s);margin-left:16px;font-variant-numeric:tabular-nums}
;

const see_through =
    \\:root{--p:#fbfaf6b3;--f:#ffffff80;--s:#46514e}@media(prefers-color-scheme:dark){:root{--p:#131917b3;--f:#1b232080;--s:#b6c1bc}}
    \\html{background:var(--p)}body{background:none}input,button{border-radius:999px;box-shadow:inset 0 1px 1px #fff6,0 1px 5px #0002}
;

/// 新しいタブの画面。篝火の灯りだけを薄く置く。入力欄はブラウザ側が重ねる。
pub const home = "<!doctype html><html lang=\"ja\"><meta charset=\"utf-8\"><title>新しいタブ</title><style>" ++
    \\html{height:100%;background:radial-gradient(60vmax 36vmax at 50% 108%,#f0854840,#0000)}
++ "</style>";

pub fn esc(a: A, out: *Out, s: []const u8) A.Error!void {
    for (s) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\'' => try out.appendSlice(a, "&#39;"),
        else => try out.append(a, c),
    };
}

/// 透かしてよいのは kagari:// の画面だけ。エラーの画面はサイトの URL のまま出るので不透明にする。
fn head(a: A, out: *Out, title: []const u8, glass: bool) A.Error!void {
    try out.appendSlice(a, "<!doctype html><html lang=\"ja\"><meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline'\"><title>");
    try esc(a, out, title);
    try out.appendSlice(a, "</title><style>" ++ style ++ "</style>");
    if (glass) try out.appendSlice(a, "<style>" ++ see_through ++ "</style>");
    try out.appendSlice(a, "<body><h1>");
    try esc(a, out, title);
    try out.appendSlice(a, "</h1>");
}

/// ローカル時刻の日付。offset は UTC からの秒数。
fn date(buf: []u8, time: i64, offset: i64) struct { day: []const u8, clock: [5]u8 } {
    const local: u64 = @intCast(@max(0, time + offset));
    const secs = std.time.epoch.EpochSeconds{ .secs = local };
    const yd = secs.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = secs.getDaySeconds();
    var clock: [5]u8 = undefined;
    _ = std.fmt.bufPrint(&clock, "{d:0>2}:{d:0>2}", .{ ds.getHoursIntoDay(), ds.getMinutesIntoHour() }) catch unreachable;
    const day = std.fmt.bufPrint(buf, "{d}年{d}月{d}日", .{ yd.year, md.month.numeric(), @as(u32, md.day_index) + 1 }) catch unreachable;
    return .{ .day = day, .clock = clock };
}

pub const List = struct {
    title: []const u8,
    action: []const u8, // 絞り込みフォームの送り先
    empty: []const u8,
    by_day: bool,
};

pub fn list(a: A, store: *const Store, what: List, query: []const u8, offset: i64) A.Error![]u8 {
    var out: Out = .empty;
    errdefer out.deinit(a);
    try head(a, &out, what.title, true);
    try out.appendSlice(a, "<form action=\"");
    try out.appendSlice(a, what.action);
    try out.appendSlice(a, "\"><input type=\"search\" name=\"q\" aria-label=\"絞り込み\" placeholder=\"題名やアドレスで絞り込む\" value=\"");
    try esc(a, &out, query);
    try out.appendSlice(a, "\"><button>絞り込む</button></form>");

    const low = try a.alloc(u8, query.len);
    defer a.free(low);
    kernels.lower(low, query);

    const items = store.list.items;
    const order = try a.alloc(u32, items.len);
    defer a.free(order);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    std.mem.sort(u32, order, items, struct {
        fn newer(all: @TypeOf(items), x: u32, y: u32) bool {
            return if (all[x].time != all[y].time) all[x].time > all[y].time else x > y;
        }
    }.newer);

    var last: [40]u8 = undefined;
    var last_len: usize = 0;
    var shown: usize = 0;
    try out.appendSlice(a, "<ul>");
    for (order) |i| {
        const e = items[i];
        if (kernels.find(e.key, std.mem.trim(u8, low, " ")) == null) continue;
        if (shown == 1000) break;
        shown += 1;
        var buf: [40]u8 = undefined;
        const d = date(&buf, e.time, offset);
        if (what.by_day and !std.mem.eql(u8, d.day, last[0..last_len])) {
            @memcpy(last[0..d.day.len], d.day);
            last_len = d.day.len;
            try out.appendSlice(a, "</ul><h2>");
            try out.appendSlice(a, d.day);
            try out.appendSlice(a, "</h2><ul>");
        }
        try out.appendSlice(a, "<li>");
        if (what.by_day) {
            try out.appendSlice(a, "<time>");
            try out.appendSlice(a, &d.clock);
            try out.appendSlice(a, "</time>");
        }
        try out.appendSlice(a, "<a href=\"");
        try esc(a, &out, e.url);
        try out.appendSlice(a, "\">");
        try esc(a, &out, e.title);
        try out.appendSlice(a, "<span>");
        try esc(a, &out, e.url);
        try out.appendSlice(a, "</span></a></li>");
    }
    try out.appendSlice(a, "</ul>");
    if (shown == 0) {
        try out.appendSlice(a, "<p>");
        try out.appendSlice(a, if (query.len > 0) "一致するものはありません。" else what.empty);
        try out.appendSlice(a, "</p>");
    }
    return out.toOwnedSlice(a);
}

/// Firefox アカウントでつながった、ほかの端末のタブ。
pub fn devices(a: A, all: anytype, signed_in: bool) A.Error![]u8 {
    var out: Out = .empty;
    errdefer out.deinit(a);
    try head(a, &out, "ほかの端末のタブ", true);
    for (all) |d| {
        try out.appendSlice(a, "<h2>");
        try esc(a, &out, d.name);
        try out.appendSlice(a, "</h2><ul>");
        for (d.tabs) |t| {
            try out.appendSlice(a, "<li><a href=\"");
            try esc(a, &out, t.url);
            try out.appendSlice(a, "\">");
            try esc(a, &out, t.title);
            try out.appendSlice(a, "<span>");
            try esc(a, &out, t.url);
            try out.appendSlice(a, "</span></a></li>");
        }
        try out.appendSlice(a, "</ul>");
    }
    if (all.len == 0) try out.appendSlice(a, if (signed_in)
        "<p>ほかの端末で開いているタブはありません。</p>"
    else
        "<p>メニューの「Firefox アカウント」からログインすると、ほかの端末で開いているタブがここに出ます。</p>");
    return out.toOwnedSlice(a);
}

/// offer_http は、証明書の異常のように http へ誘導すると危険な場合に false にする。
pub fn failure(a: A, uri: []const u8, reason: []const u8, offer_http: bool) A.Error![]u8 {
    var out: Out = .empty;
    errdefer out.deinit(a);
    try head(a, &out, "ページを開けませんでした", false);
    try out.appendSlice(a, "<p>");
    try esc(a, &out, uri);
    try out.appendSlice(a, "</p><p>");
    try esc(a, &out, reason);
    try out.appendSlice(a, "</p><p><a href=\"");
    try esc(a, &out, uri);
    try out.appendSlice(a, "\">もう一度試す</a>");
    if (offer_http and std.mem.startsWith(u8, uri, "https://")) {
        try out.appendSlice(a, "　<a href=\"http://");
        try esc(a, &out, uri[8..]);
        try out.appendSlice(a, "\">暗号化なし (http) で開く</a>");
    }
    try out.appendSlice(a, "</p>");
    return out.toOwnedSlice(a);
}

test list {
    const t = std.testing;
    var s = Store.init(t.allocator);
    defer s.deinit();
    try s.put("https://e.com/?a=1&b=\"x", "<script>", 1_766_361_600); // 2025-12-22 00:00 UTC
    const l = List{ .title = "履歴", .action = "/history", .empty = "なし", .by_day = true };
    const html = try list(t.allocator, &s, l, "", 9 * 3600);
    defer t.allocator.free(html);
    try t.expect(std.mem.indexOf(u8, html, "2025年12月22日") != null);
    try t.expect(std.mem.indexOf(u8, html, "09:00") != null);
    try t.expect(std.mem.indexOf(u8, html, "<script>") == null);
    try t.expect(std.mem.indexOf(u8, html, "&amp;b=&quot;x") != null);
    const none = try list(t.allocator, &s, l, "無い語", 0);
    defer t.allocator.free(none);
    try t.expect(std.mem.indexOf(u8, none, "一致するものはありません") != null);
}

test devices {
    const t = std.testing;
    const Tab = struct { url: []const u8, title: []const u8 };
    const Device = struct { name: []const u8, tabs: []const Tab };
    const html = try devices(t.allocator, @as([]const Device, &.{.{ .name = "<b>", .tabs = &.{.{ .url = "https://e.com/?a&b", .title = "x\"y" }} }}), true);
    defer t.allocator.free(html);
    try t.expect(std.mem.indexOf(u8, html, "<h2>&lt;b&gt;</h2>") != null);
    try t.expect(std.mem.indexOf(u8, html, "href=\"https://e.com/?a&amp;b\">x&quot;y") != null);
}
