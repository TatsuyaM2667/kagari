//! 履歴とブックマーク。どちらも 1 行 1 件の TSV ファイルで持つ。
const std = @import("std");
const A = std.mem.Allocator;

const kernels = @import("kernels.zig");

/// 終端の 0 を付けてつなぐ。解放は std.heap.c_allocator で行う。
pub fn join(parts: []const []const u8) [:0]u8 {
    const m = std.heap.c_allocator;
    const joined = std.mem.concat(m, u8, parts) catch @panic("メモリ不足");
    defer m.free(joined);
    return dupeZ(m, joined) catch @panic("メモリ不足");
}

pub fn dupeZ(a: A, s: []const u8) A.Error![:0]u8 {
    const out = try a.allocSentinel(u8, s.len, 0);
    @memcpy(out, s);
    return out;
}

pub const Entry = struct {
    url: [:0]const u8,
    title: [:0]const u8,
    key: []const u8, // 「題名 改行 URL」を小文字にしたもの。照合に使う
    time: i64,
    visits: u32 = 1,
};

pub const Match = struct { entry: *const Entry, score: i64 };

pub const Store = struct {
    a: A,
    list: std.ArrayList(Entry) = .empty,
    by_url: std.StringHashMapUnmanaged(usize) = .empty,
    lines: usize = 0, // 読み込んだ行数。増えすぎたら書き直す

    pub fn init(a: A) Store {
        return .{ .a = a };
    }

    pub fn clear(s: *Store) void {
        for (s.list.items) |e| s.freeEntry(e);
        s.list.clearRetainingCapacity();
        s.by_url.clearRetainingCapacity();
        s.lines = 0;
    }

    pub fn deinit(s: *Store) void {
        s.clear();
        s.list.deinit(s.a);
        s.by_url.deinit(s.a);
    }

    fn freeEntry(s: *Store, e: Entry) void {
        s.a.free(e.url);
        s.a.free(e.title);
        s.a.free(e.key);
    }

    fn make(s: *Store, url: []const u8, title: []const u8, time: i64) A.Error!Entry {
        const u = try dupeZ(s.a, url);
        errdefer s.a.free(u);
        const t = try dupeZ(s.a, if (title.len > 0) title else url);
        errdefer s.a.free(t);
        for (t) |*c| if (c.* < 0x20) {
            c.* = ' '; // 改行やタブは TSV を壊すので空白にする
        };
        const k = try s.a.alloc(u8, t.len + 1 + u.len);
        kernels.lower(k[0..t.len], t);
        k[t.len] = '\n';
        kernels.lower(k[t.len + 1 ..], u);
        return .{ .url = u, .title = t, .key = k, .time = time };
    }

    /// 既にある URL なら題名と時刻を新しくし、訪問回数を増やす。
    /// 時刻も同じなら、同じ訪問の題名があとから分かったものとして扱う。
    pub fn put(s: *Store, url: []const u8, title: []const u8, time: i64) A.Error!void {
        for (url) |c| if (c <= 0x20) return; // 正しい URL には現れない
        var e = try s.make(url, title, time);
        errdefer s.freeEntry(e);
        if (s.by_url.get(url)) |i| {
            const old = s.list.items[i];
            e.visits = if (old.time == time) old.visits else old.visits + 1;
            _ = s.by_url.remove(url);
            s.freeEntry(old);
            s.list.items[i] = e;
            try s.by_url.put(s.a, e.url, i);
            return;
        }
        try s.list.append(s.a, e);
        errdefer _ = s.list.pop();
        try s.by_url.put(s.a, e.url, s.list.items.len - 1);
    }

    pub fn has(s: *const Store, url: []const u8) bool {
        return s.by_url.contains(url);
    }

    pub fn remove(s: *Store, url: []const u8) void {
        const kv = s.by_url.fetchRemove(url) orelse return;
        const e = s.list.orderedRemove(kv.value);
        s.freeEntry(e);
        for (s.list.items[kv.value..], kv.value..) |x, i| {
            if (s.by_url.getPtr(x.url)) |p| p.* = i;
        }
    }

    pub fn parse(s: *Store, data: []const u8) A.Error!void {
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| {
            var f = std.mem.splitScalar(u8, line, '\t');
            const time = std.fmt.parseInt(i64, f.next() orelse continue, 10) catch continue;
            const url = f.next() orelse continue;
            if (url.len == 0) continue;
            try s.put(url, f.next() orelse "", time);
            s.lines += 1;
        }
    }

    pub fn formatLine(s: *Store, out: *std.ArrayList(u8), e: Entry) A.Error!void {
        var buf: [24]u8 = undefined;
        try out.appendSlice(s.a, std.fmt.bufPrint(&buf, "{d}\t", .{e.time}) catch unreachable);
        try out.appendSlice(s.a, e.url);
        try out.append(s.a, '\t');
        try out.appendSlice(s.a, e.title);
        try out.append(s.a, '\n');
    }

    /// 入力の空白区切りの語をすべて含むものを、よく使う順・新しい順に返す。
    pub fn match(s: *const Store, input: []const u8, now: i64, out: []Match) []Match {
        var low_buf: [256]u8 = undefined;
        if (input.len == 0 or input.len > low_buf.len) return out[0..0];
        const low = low_buf[0..input.len];
        kernels.lower(low, input);
        var n: usize = 0;
        outer: for (s.list.items) |*e| {
            var words = std.mem.tokenizeScalar(u8, low, ' ');
            var score: i64 = 0;
            while (words.next()) |w| {
                const at = kernels.find(e.key, w) orelse continue :outer;
                const url_at = std.mem.indexOfScalar(u8, e.key, '\n').? + 1;
                if (at == 0) score += 20;
                // ホスト名の先頭に一致したものを最優先にする
                const host_at = url_at + (std.mem.indexOf(u8, e.key[url_at..], "://") orelse 0) + 3;
                if (host_at <= e.key.len) {
                    const rest = e.key[host_at..];
                    const bare = if (std.mem.startsWith(u8, rest, "www.")) rest[4..] else rest;
                    if (std.mem.startsWith(u8, bare, w) or std.mem.startsWith(u8, rest, w)) score += 60;
                }
            }
            const days: i64 = @divTrunc(@max(0, now - e.time), 86400); // 型を書かないと符号なしになり、下の引き算で落ちる
            score += @min(e.visits, 40);
            score += @max(0, 30 - days);
            // 挿入ソートで上位だけを保つ
            var i = n;
            while (i > 0 and out[i - 1].score < score) : (i -= 1) {
                if (i < out.len) out[i] = out[i - 1];
            }
            if (i < out.len) {
                out[i] = .{ .entry = e, .score = score };
                n = @min(n + 1, out.len);
            }
        }
        return out[0..n];
    }
};

test Store {
    const t = std.testing;
    var s = Store.init(t.allocator);
    defer s.deinit();
    try s.parse("100\thttps://ziglang.org/\tZig\tx\n壊れた行\n200\thttps://example.com/zig\tExample\n300\thttps://ziglang.org/\tZig Home\n");
    try t.expectEqual(2, s.list.items.len);
    try t.expectEqual(2, s.list.items[0].visits);
    try t.expectEqualStrings("Zig Home", s.list.items[0].title);

    var out: [4]Match = undefined;
    var m = s.match("ZIG", 300, &out);
    try t.expectEqual(2, m.len);
    try t.expectEqualStrings("https://ziglang.org/", m[0].entry.url);
    m = s.match("zig exam", 300, &out);
    try t.expectEqual(1, m.len);
    var one: [1]Match = undefined;
    try t.expectEqualStrings("https://ziglang.org/", s.match("zig", 300, &one)[0].entry.url);

    try t.expectEqual(2, s.match("zig", 300 + 400 * 86400, &out).len); // 30 日より古い履歴

    try s.put("https://c.example/", "改行\nと\tタブ", 1);
    try t.expectEqualStrings("改行 と タブ", s.list.items[2].title);
    try s.put("https://bad url/", "", 1);
    try t.expectEqual(3, s.list.items.len);

    try s.put("https://c.example/", "題名", 1);
    try t.expectEqual(1, s.list.items[2].visits);
    try t.expectEqualStrings("題名", s.list.items[2].title);

    s.remove("https://ziglang.org/");
    try t.expect(!s.has("https://ziglang.org/"));
    try t.expect(s.has("https://c.example/"));
    s.remove("https://c.example/");
    try t.expectEqual(1, s.list.items.len);
    try s.put("https://example.com/zig", "again", 9);
    try t.expectEqual(1, s.list.items.len);
}
