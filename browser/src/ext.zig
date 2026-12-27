//! Firefox の拡張機能 (WebExtensions) を動かす。
//!
//! browser.* の中身は ext.js にあり、ここは保存、タブの操作、伝言の中継を受け持つ。
//! 拡張機能ごとに分離された実行環境と、推測できない名前の通信口を割り当てるので、サイトからは使えない。
//! プライベートウィンドウでは動かさない。
const std = @import("std");
const a = std.heap.c_allocator;
const Value = std.json.Value;

const address = @import("address.zig");
const c = @import("c.zig");
const join = @import("store.zig").join;
const main = @import("main.zig");
const Window = main.Window;

const Out = std.ArrayList(u8);
pub const scheme = "moz-extension";
const shim_source = @embedFile("ext.js");

fn oom() noreturn {
    @panic("メモリ不足");
}

const Ext = struct {
    id: []const u8,
    uuid: [:0]const u8,
    name: [:0]const u8,
    dir: [:0]const u8, // pkg/ と保存データを持つフォルダ
    pipe: [:0]const u8,
    manifest: Value,
    shim: [:0]const u8,
    background: ?[:0]const u8,
    icon: ?[:0]const u8,
    popup: [:0]u8,
    badge: [:0]u8,
    title: [:0]u8,
    view: c.Opt = null, // 背景ページ
    ready: bool = true,
    reason: []const u8,
    held: std.ArrayList(Held) = .empty, // 背景ページの準備を待つ伝言
    scripts: ?std.json.Parsed(Value) = null, // 実行中に登録されたスクリプト
    menus: ?std.json.Parsed(Value) = null,

    const Held = struct { call: Call, from: []u8, raw: []u8 };

    fn url(e: *Ext, path: []const u8) [:0]u8 {
        return join(&.{ scheme ++ "://", e.uuid, "/", std.mem.trimStart(u8, path, "/") });
    }

    fn may(e: *Ext, permission: []const u8) bool {
        for (items(get(e.manifest, "permissions"))) |p| if (eq(text(p), permission)) return true;
        return false;
    }

    /// manifest で求めたサイトか。確認画面で利用者が認めた範囲でもある。
    fn reaches(e: *Ext, uri: []const u8) bool {
        for ([_][]const u8{ "permissions", "host_permissions" }) |k| {
            for (items(get(e.manifest, k))) |p| if (matches(text(p), uri)) return true;
        }
        for (items(get(e.manifest, "content_scripts"))) |s| {
            for (items(get(s, "matches"))) |p| if (matches(text(p), uri)) return true;
        }
        return false;
    }
};

/// 拡張機能の実行環境 1 つ。ページ、iframe、背景ページのそれぞれにできる。
const Context = struct {
    id: []u8,
    ext: *Ext,
    view: c.Ptr,
    page: bool,
    frame: i64,
    queue: Out = .empty,
    call: ?Call = null, // 次の出来事を待っている返事
};

/// ページからの呼び出し。ok か fail をちょうど 1 度だけ呼ぶ。
const Call = struct {
    value: c.Ptr,
    reply: c.Ptr,

    fn ok(x: Call, json: []const u8) void {
        const z = join(&.{json});
        defer a.free(z);
        const v = c.jsc_value_new_string(c.jsc_value_get_context(x.value), z);
        c.webkit_script_message_reply_return_value(x.reply, v);
        c.g_object_unref(v);
        x.end();
    }
    fn fail(x: Call, message: []const u8) void {
        const z = join(&.{message});
        defer a.free(z);
        c.webkit_script_message_reply_return_error_message(x.reply, z);
        x.end();
    }
    fn end(x: Call) void {
        c.g_object_unref(x.value);
        c.webkit_script_message_reply_unref(x.reply);
    }
};

const Link = struct { ext: *Ext, view: c.Ptr };

// 削除した拡張機能の Ext は、遅れて届く通知が参照するので解放しない
var all: std.ArrayList(*Ext) = .empty;
var contexts: std.ArrayList(*Context) = .empty;
var root: [:0]u8 = undefined;
var next_id: usize = 1;

// ---------------------------------------------------------------------------
// JSON と照合

pub fn get(v: ?Value, key: []const u8) ?Value {
    const x = v orelse return null;
    return if (x == .object) x.object.get(key) else null;
}
pub fn text(v: ?Value) []const u8 {
    const x = v orelse return "";
    return if (x == .string) x.string else "";
}
pub fn items(v: ?Value) []const Value {
    const x = v orelse return &.{};
    return if (x == .array) x.array.items else &.{};
}
pub fn truth(v: ?Value) bool {
    const x = v orelse return false;
    return x == .bool and x.bool;
}
pub fn int(v: ?Value) ?i64 {
    const x = v orelse return null;
    return if (x == .integer) x.integer else null;
}
fn eq(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}
fn add(o: *Out, s: []const u8) void {
    o.appendSlice(a, s) catch oom();
}
fn addNum(o: *Out, n: i64) void {
    var b: [24]u8 = undefined;
    add(o, std.fmt.bufPrint(&b, "{d}", .{n}) catch unreachable);
}

/// JSON の文字列。スクリプトの中にも置けるよう U+2028/2029 は避けず、制御文字だけを逃がす (ES2019 で合法)。
fn addStr(o: *Out, s: []const u8) void {
    add(o, "\"");
    for (s) |ch| switch (ch) {
        '"', '\\' => {
            o.append(a, '\\') catch oom();
            o.append(a, ch) catch oom();
        },
        0...0x1f => {
            var b: [8]u8 = undefined;
            add(o, std.fmt.bufPrint(&b, "\\u{x:0>4}", .{ch}) catch unreachable);
        },
        else => o.append(a, ch) catch oom(),
    };
    add(o, "\"");
}

/// 先頭の BOM と // の注釈を取り除く。Firefox は manifest.json での注釈を認めている。
fn plainJson(src: []const u8) []u8 {
    var o: Out = .empty;
    var i: usize = if (std.mem.startsWith(u8, src, "\xef\xbb\xbf")) 3 else 0;
    var quoted = false;
    while (i < src.len) : (i += 1) {
        if (quoted and src[i] == '\\' and i + 1 < src.len) {
            add(&o, src[i .. i + 2]);
            i += 1;
            continue;
        }
        if (src[i] == '"') quoted = !quoted;
        if (!quoted and std.mem.startsWith(u8, src[i..], "//")) {
            while (i < src.len and src[i] != '\n') i += 1;
            if (i == src.len) break;
        }
        o.append(a, src[i]) catch oom();
    }
    return o.toOwnedSlice(a) catch oom();
}

fn glob(pattern: []const u8, s: []const u8) bool {
    var p: usize = 0;
    var i: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (i < s.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            p += 1;
            mark = i;
        } else if (p < pattern.len and pattern[p] == s[i]) {
            p += 1;
            i += 1;
        } else if (star) |x| {
            p = x + 1;
            mark += 1;
            i = mark;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// WebExtensions の照合パターン (*://*.example.com/* など)。
fn matches(pattern: []const u8, uri: []const u8) bool {
    const at = std.mem.indexOf(u8, uri, "://") orelse return false;
    const kind = uri[0..at];
    const web = eq(kind, "http") or eq(kind, "https");
    if (eq(pattern, "<all_urls>")) return web or eq(kind, "file");
    const mark = std.mem.indexOf(u8, pattern, "://") orelse return false;
    if (!(if (eq(pattern[0..mark], "*")) web else eq(pattern[0..mark], kind))) return false;
    const want = pattern[mark + 3 ..];
    const have = uri[at + 3 ..];
    const w = std.mem.indexOfScalar(u8, want, '/') orelse return false;
    const h = std.mem.indexOfScalar(u8, have, '/') orelse have.len;
    var host = have[0..h];
    if (std.mem.lastIndexOfScalar(u8, host, '@')) |i| host = host[i + 1 ..];
    if (std.mem.indexOfScalar(u8, want[0..w], ':') == null) {
        if (std.mem.lastIndexOfScalar(u8, host, ':')) |i| host = host[0..i];
    }
    const site = want[0..w];
    const same = if (eq(site, "*")) true else if (std.mem.startsWith(u8, site, "*."))
        eq(host, site[2..]) or std.mem.endsWith(u8, host, site[1..])
    else
        glob(site, host);
    if (!same) return false;
    var path = if (h == have.len) "/" else have[h..];
    if (std.mem.indexOfScalar(u8, path, '#')) |i| path = path[0..i];
    return glob(want[w..], path);
}

test matches {
    const t = std.testing;
    try t.expect(matches("<all_urls>", "https://a.example/x"));
    try t.expect(!matches("<all_urls>", "kagari://app/"));
    try t.expect(matches("*://*.example.com/*", "https://example.com/"));
    try t.expect(matches("*://*.example.com/*", "http://a.b.example.com:8080/x?y"));
    try t.expect(!matches("*://*.example.com/*", "https://notexample.com/"));
    try t.expect(!matches("https://example.com/*", "https://example.com@evil.test/"));
    try t.expect(!matches("https://example.com/*", "https://evil.test/https://example.com/"));
    try t.expect(matches("https://example.com/a*c", "https://example.com/abbc#z"));
    try t.expect(!matches("https://example.com/a", "https://example.com/ab"));
}

test plainJson {
    const s = plainJson("\xef\xbb\xbf{ // 注釈\n\"a\": \"http://x \\\" // y\" }");
    defer a.free(s);
    const p = try std.json.parseFromSlice(Value, a, s, .{});
    defer p.deinit();
    try std.testing.expectEqualStrings("http://x \" // y", text(get(p.value, "a")));
}

// ---------------------------------------------------------------------------
// ファイル

fn read(path: c.Str) ?[]u8 {
    var p: ?[*]u8 = null;
    var n: usize = 0;
    if (c.g_file_get_contents(path, &p, &n, null) == 0) return null;
    return p.?[0..n];
}
fn exists(path: c.Str) bool {
    return c.g_file_test(path, 1 << 4) != 0;
}
fn write(path: c.Str, data: []const u8) bool {
    return c.g_file_set_contents_full(path, data.ptr, @intCast(data.len), 1, 0o600, null) != 0;
}
extern fn realpath(path: c.Str, out: c.Opt) ?[*:0]u8;
extern fn free(p: c.Opt) void;
extern fn remove(path: c.Str) c_int;
extern fn rename(from: c.Str, to: c.Str) c_int;

fn decoded(path: []const u8) ?[:0]u8 {
    const z = join(&.{path});
    defer a.free(z);
    const s = c.g_uri_unescape_string(z, "/") orelse return null;
    defer c.g_free(s);
    return join(&.{std.mem.span(s)});
}

/// パッケージの中のファイルを読む。シンボリックリンクや .. で外へ出る場合は読まない。
fn packaged(dir: []const u8, path: []const u8) ?[]u8 {
    const base = join(&.{ dir, "/pkg/" });
    defer a.free(base);
    const want = join(&.{ base, std.mem.trimStart(u8, path, "/") });
    defer a.free(want);
    const real_base = realpath(base, null) orelse return null;
    defer free(real_base);
    const real = realpath(want, null) orelse return null;
    defer free(real);
    const b = std.mem.span(real_base);
    const r = std.mem.span(real);
    if (!std.mem.startsWith(u8, r, b) or r.len <= b.len or r[b.len] != '/') return null;
    return read(real);
}

fn deleteTree(path: [:0]const u8) void {
    // リンクの先はたどらない
    if (c.g_file_test(path, 1 << 1) == 0) if (c.g_dir_open(path, 0, null)) |d| {
        while (c.g_dir_read_name(d)) |n| {
            const child = join(&.{ path, "/", std.mem.span(n) });
            defer a.free(child);
            deleteTree(child);
        }
        c.g_dir_close(d);
    };
    _ = remove(path);
}

fn randomId() [:0]u8 {
    const s = c.g_uuid_string_random();
    defer c.g_free(s);
    return join(&.{std.mem.span(s)});
}

// ---------------------------------------------------------------------------
// 読み込みと背景ページ

pub fn start() void {
    root = join(&.{ main.app.data_dir, "/extensions" });
    _ = c.g_mkdir_with_parents(root, 0o700);
    const session = join(&.{ main.app.cache_dir, "/extension-session" });
    defer a.free(session);
    deleteTree(session);
    const d = c.g_dir_open(root, 0, null) orelse return;
    defer c.g_dir_close(d);
    while (c.g_dir_read_name(d)) |n| {
        const name = std.mem.span(n);
        const dir = join(&.{ root, "/", name });
        if (name[0] == '.') { // 途中でやめた追加の残り
            deleteTree(dir);
            continue;
        }
        if (load(dir, name, "")) |e| run(e) else std.debug.print("kagari: 拡張機能を読めません: {s}\n", .{dir});
    }
}

const Pack = struct { manifest: Value, id: []const u8, name: [:0]u8, messages: [:0]u8 };

/// manifest.json と翻訳を読む。dir には pkg/ が必要。
fn inspect(dir: []const u8) ?Pack {
    const src = packaged(dir, "manifest.json") orelse return null;
    defer c.g_free(src.ptr);
    const parsed = std.json.parseFromSlice(Value, a, plainJson(src), .{}) catch return null;
    const m = parsed.value;
    const version = int(get(m, "manifest_version")) orelse return null;
    if (version != 2 and version != 3 or text(get(m, "name")).len == 0) return null;

    var name = text(get(m, "name"));
    var messages: Out = .empty;
    add(&messages, "[");
    const fallback = text(get(m, "default_locale"));
    var found = false;
    for ([_][]const u8{ "ja", if (fallback.len > 0) fallback else "en", "en" }) |lang| {
        const path = join(&.{ "_locales/", lang, "/messages.json" });
        defer a.free(path);
        const raw = packaged(dir, path) orelse continue;
        defer c.g_free(raw.ptr);
        const clean = plainJson(raw);
        const t = std.json.parseFromSlice(Value, a, clean, .{}) catch continue;
        if (messages.items.len > 1) add(&messages, ",");
        add(&messages, clean);
        if (found or !std.mem.startsWith(u8, name, "__MSG_") or name.len < 9 or t.value != .object) continue;
        const key = name[6 .. name.len - 2];
        var it = t.value.object.iterator();
        while (it.next()) |kv| if (std.ascii.eqlIgnoreCase(kv.key_ptr.*, key)) {
            name = text(get(kv.value_ptr.*, "message"));
            found = true;
            break;
        };
    }
    add(&messages, "]");
    const own = for ([_][]const u8{ "browser_specific_settings", "applications" }) |k| {
        const s = text(get(get(get(m, k), "gecko"), "id"));
        if (s.len > 0) break s;
    } else text(get(m, "name"));
    return .{ .manifest = m, .id = own, .name = join(&.{name}), .messages = join(&.{messages.items}) };
}

fn load(dir: [:0]const u8, uuid: []const u8, reason: []const u8) ?*Ext {
    const p = inspect(dir) orelse return null;
    const m = p.manifest;
    const bg = get(m, "background");
    const background: ?[:0]const u8 = if (text(get(bg, "page")).len > 0)
        join(&.{ "/", std.mem.trimStart(u8, text(get(bg, "page")), "/") })
    else if (items(get(bg, "scripts")).len > 0 or text(get(bg, "service_worker")).len > 0) join(&.{"/_generated_background_page.html"}) else null;
    const act = get(m, "action") orelse get(m, "browser_action") orelse get(m, "page_action");
    const e = a.create(Ext) catch oom();
    e.* = .{
        .id = p.id,
        .uuid = join(&.{uuid}),
        .name = p.name,
        .dir = dir,
        .pipe = randomId(),
        .manifest = m,
        .shim = undefined,
        .background = background,
        .icon = bestIcon(dir, get(m, "icons") orelse get(act, "default_icon")),
        .popup = undefined,
        .badge = join(&.{""}),
        .title = join(&.{p.name}),
        .reason = reason,
    };
    const popup = text(get(act, "default_popup"));
    e.popup = if (popup.len > 0) e.url(popup) else join(&.{""});

    var o: Out = .empty;
    defer o.deinit(a);
    add(&o, std.mem.trimEnd(u8, shim_source, " \n;"));
    add(&o, "({id:");
    addStr(&o, e.id);
    add(&o, ",uuid:");
    addStr(&o, e.uuid);
    add(&o, ",pipe:");
    addStr(&o, e.pipe);
    add(&o, ",lang:'ja',background:");
    addStr(&o, background orelse "");
    add(&o, ",manifest:");
    const raw = packaged(dir, "manifest.json").?;
    defer c.g_free(raw.ptr);
    const clean = plainJson(raw);
    defer a.free(clean);
    add(&o, clean);
    add(&o, ",messages:");
    add(&o, p.messages);
    add(&o, "});\n");
    a.free(p.messages);
    e.shim = join(&.{o.items});
    all.append(a, e) catch oom();
    return e;
}

fn bestIcon(dir: []const u8, icons: ?Value) ?[:0]const u8 {
    const v = icons orelse return null;
    var path: []const u8 = text(v);
    if (v == .object) {
        var best: i64 = 0;
        var it = v.object.iterator();
        while (it.next()) |kv| {
            const n = std.fmt.parseInt(i64, kv.key_ptr.*, 10) catch continue;
            if (path.len == 0 or (best < 32 and n > best) or (n >= 32 and n < best)) {
                best = n;
                path = text(kv.value_ptr.*);
            }
        }
    }
    if (path.len == 0) return null;
    return join(&.{ dir, "/pkg/", std.mem.trimStart(u8, path, "/") });
}

/// 背景ページを開く。画面には出さない。
fn run(e: *Ext) void {
    const path = e.background orelse return;
    e.ready = false;
    const v = makeView(e);
    e.view = v;
    c.connect(v, "web-process-terminated", &onBackgroundCrash, e);
    const uri = e.url(path);
    defer a.free(uri);
    c.webkit_web_view_load_uri(v, uri);
}

fn onBackgroundCrash(v: c.Ptr, _: c_int, data: c.Opt) callconv(.c) void {
    const e: *Ext = @ptrCast(@alignCast(data.?));
    forget(v);
    std.debug.print("kagari: 拡張機能の背景ページが停止しました: {s}\n", .{e.name});
    e.view = null; // 落ち続けるのを避けるため、開き直すのは次の起動か再読み込みのとき
    release(e);
}

fn stop(e: *Ext) void {
    if (e.view) |v| {
        forget(v);
        c.webkit_web_view_try_close(v);
        c.g_object_unref(v);
        e.view = null;
    }
    release(e);
}

/// 拡張機能の画面 (背景ページとポップアップ) 用のビュー。求めたサイトとは CORS の制限なしで通信できる。
fn makeView(e: *Ext) c.Ptr {
    const v = c.g_object_ref_sink(c.g_object_new(c.webkit_web_view_get_type(), "network-session", main.app.session, "settings", main.app.settings, "user-content-manager", content(false), @as(?*anyopaque, null)));
    bind(v);
    var list: std.ArrayList(?c.Str) = .empty;
    defer {
        for (list.items) |x| if (x) |s| a.free(std.mem.span(s));
        list.deinit(a);
    }
    for ([_][]const u8{ "permissions", "host_permissions" }) |k| for (items(get(e.manifest, k))) |p| expand(&list, text(p));
    list.append(a, null) catch oom();
    c.webkit_web_view_set_cors_allowlist(v, list.items.ptr);
    return v;
}

/// WebKit は <all_urls> と *:// の片方しか読まないので、書き下す。
fn expand(list: *std.ArrayList(?c.Str), pattern: []const u8) void {
    if (eq(pattern, "<all_urls>")) {
        for ([_][]const u8{ "http://*/*", "https://*/*", "file:///*" }) |s| list.append(a, join(&.{s}).ptr) catch oom();
    } else if (std.mem.startsWith(u8, pattern, "*://")) {
        for ([_][]const u8{ "http", "https" }) |s| list.append(a, join(&.{ s, pattern[1..] }).ptr) catch oom();
    } else if (std.mem.indexOf(u8, pattern, "://") != null) list.append(a, join(&.{pattern}).ptr) catch oom();
}

// ---------------------------------------------------------------------------
// ビューへの組み込み

/// 新しいビューに渡す設定。広告ブロックと、通常のウィンドウなら拡張機能を入れる。
pub fn content(private: bool) c.Ptr {
    const m = c.webkit_user_content_manager_new();
    if (main.app.block_ads) if (main.app.filter) |f| c.webkit_user_content_manager_add_filter(m, f);
    if (!private) for (all.items) |e| {
        open(e, m);
        inject(e, m);
    };
    return m;
}

fn open(e: *Ext, m: c.Ptr) void {
    _ = c.webkit_user_content_manager_register_script_message_handler_with_reply(m, e.pipe, e.uuid);
    _ = c.webkit_user_content_manager_register_script_message_handler_with_reply(m, e.pipe, null);
}

/// content() で作ったビューの通信を受け取り始める。
pub fn bind(v: c.Ptr) void {
    c.g_object_set_data(v, "id", @ptrFromInt(next_id));
    next_id += 1;
    for (all.items) |e| listen(e, v);
}

fn listen(e: *Ext, v: c.Ptr) void {
    const l = a.create(Link) catch oom();
    l.* = .{ .ext = e, .view = v };
    const signal = join(&.{ "script-message-with-reply-received::", e.pipe });
    defer a.free(signal);
    _ = c.g_signal_connect_data(c.webkit_web_view_get_user_content_manager(v), signal, &onMessage, l, &dropLink, 0);
}

fn dropLink(data: c.Opt, _: c.Opt) callconv(.c) void {
    a.destroy(@as(*Link, @ptrCast(@alignCast(data.?))));
}

const Strings = struct {
    list: std.ArrayList(?c.Str) = .empty,
    fn from(v: ?Value) Strings {
        var s: Strings = .{};
        for (items(v)) |p| expand(&s.list, text(p));
        s.list.append(a, null) catch oom();
        return s;
    }
    fn deinit(s: *Strings) void {
        for (s.list.items) |x| if (x) |z| a.free(std.mem.span(z));
        s.list.deinit(a);
    }
};

fn addScript(m: c.Ptr, source: c.Str, frames: bool, at_end: bool, world: ?c.Str, allow: [*]const ?c.Str, block: ?[*]const ?c.Str) void {
    const s = if (world) |w|
        c.webkit_user_script_new_for_world(source, @intFromBool(!frames), @intFromBool(at_end), w, allow, block)
    else
        c.webkit_user_script_new(source, @intFromBool(!frames), @intFromBool(at_end), allow, block);
    c.webkit_user_content_manager_add_script(m, s);
    c.webkit_user_script_unref(s);
}

fn inject(e: *Ext, m: c.Ptr) void {
    const own = join(&.{ scheme ++ "://", e.uuid, "/*" });
    defer a.free(own);
    addScript(m, e.shim, true, false, null, &[_]?c.Str{ own, null }, null);
    for (items(get(e.manifest, "content_scripts"))) |s| injectOne(e, m, s, .{ "exclude_matches", "all_frames", "run_at" });
    if (e.scripts) |p| for (items(p.value)) |s| injectOne(e, m, s, .{ "excludeMatches", "allFrames", "runAt" });
}

fn injectOne(e: *Ext, m: c.Ptr, s: Value, keys: [3][]const u8) void {
    var allow = Strings.from(get(s, "matches"));
    defer allow.deinit();
    if (allow.list.items.len == 1) return; // 空の一覧は「すべてのサイト」の意味になる
    var block = Strings.from(get(s, keys[0]));
    defer block.deinit();
    const frames = truth(get(s, keys[1]));
    const at_end = !eq(text(get(s, keys[2])), "document_start");
    const world: ?c.Str = if (eq(text(get(s, "world")), "MAIN")) null else e.uuid;

    for (items(get(s, "css"))) |f| {
        const css = packaged(e.dir, text(f)) orelse continue;
        defer c.g_free(css.ptr);
        addStyle(e, m, css, frames, &allow, &block);
    }
    if (text(get(s, "style")).len > 0) addStyle(e, m, text(get(s, "style")), frames, &allow, &block);
    // 2 回目以降の実行では何もしないので、組ごとに入れてよい
    if (world != null) addScript(m, e.shim, frames, false, world, allow.list.items.ptr, block.list.items.ptr);
    for (items(get(s, "js"))) |f| {
        const js = packaged(e.dir, text(f)) orelse {
            std.debug.print("kagari: {s}: {s} がありません\n", .{ e.name, text(f) });
            continue;
        };
        defer c.g_free(js.ptr);
        const z = join(&.{js});
        defer a.free(z);
        addScript(m, z, frames, at_end, world, allow.list.items.ptr, block.list.items.ptr);
    }
    if (text(get(s, "code")).len > 0) {
        const z = join(&.{text(get(s, "code"))});
        defer a.free(z);
        addScript(m, z, frames, at_end, world, allow.list.items.ptr, block.list.items.ptr);
    }
}

fn addStyle(e: *Ext, m: c.Ptr, css: []const u8, frames: bool, allow: *Strings, block: *Strings) void {
    const z = localCss(e, css);
    defer a.free(z);
    const s = c.webkit_user_style_sheet_new(z, @intFromBool(!frames), 1, allow.list.items.ptr, block.list.items.ptr);
    c.webkit_user_content_manager_add_style_sheet(m, s);
    c.webkit_user_style_sheet_unref(s);
}

fn localCss(e: *Ext, css: []const u8) [:0]u8 {
    const s = std.mem.replaceOwned(u8, a, css, "__MSG_@@extension_id__", e.uuid) catch oom();
    defer a.free(s);
    return join(&.{s});
}

/// 拡張機能の増減を、開いているすべてのタブに反映する。
fn rebuild(added: ?*Ext) void {
    for (main.app.windows.items) |w| {
        if (w.private) continue;
        for (0..@intCast(c.gtk_notebook_get_n_pages(w.book))) |i| {
            refresh(c.gtk_notebook_get_nth_page(w.book, @intCast(i)) orelse continue, added);
        }
    }
    // 他の拡張機能の背景ページには差し込むものがない
}

fn refresh(v: c.Ptr, added: ?*Ext) void {
    const m = c.webkit_web_view_get_user_content_manager(v);
    if (added) |e| {
        open(e, m);
        listen(e, v);
    }
    c.webkit_user_content_manager_remove_all_scripts(m);
    c.webkit_user_content_manager_remove_all_style_sheets(m);
    for (all.items) |e| inject(e, m);
}

// ---------------------------------------------------------------------------
// 伝言の中継

fn onMessage(_: c.Ptr, value: c.Ptr, reply: c.Ptr, data: c.Opt) callconv(.c) c_int {
    const l: *Link = @ptrCast(@alignCast(data.?));
    const s = c.jsc_value_to_string(value);
    defer c.g_free(s);
    const call: Call = .{ .value = c.g_object_ref(value), .reply = c.webkit_script_message_reply_ref(reply) };
    const p = std.json.parseFromSlice(Value, a, std.mem.span(s), .{}) catch {
        call.fail("bad request");
        return 1;
    };
    defer p.deinit();
    if (std.mem.indexOfScalar(*Ext, all.items, l.ext) == null) {
        call.fail("extension was removed");
        return 1;
    }
    handle(l.ext, l.view, call, p.value);
    return 1;
}

fn find(id: []const u8) ?*Context {
    for (contexts.items) |x| if (eq(x.id, id)) return x;
    return null;
}

fn handle(e: *Ext, v: c.Ptr, call: Call, q: Value) void {
    const op = text(get(q, "op"));
    const id = text(get(q, "ctx"));
    const arg = get(q, "a");
    if (eq(op, "bye")) {
        if (find(id)) |x| drop(x);
        return call.ok("");
    }
    const ctx = find(id) orelse blk: {
        const x = a.create(Context) catch oom();
        x.* = .{ .id = a.dupe(u8, id) catch oom(), .ext = e, .view = v, .page = truth(get(q, "page")), .frame = int(get(q, "frame")) orelse 0 };
        contexts.append(a, x) catch oom();
        break :blk x;
    };
    if (eq(op, "poll")) {
        if (ctx.call) |old| old.ok("");
        ctx.call = call;
        return flush(ctx);
    }
    if (eq(op, "post")) {
        const raw = text(get(q, "raw"));
        // 背景ページが受け取れるようになるまで待たせる
        if (!e.ready and eq(text(get(arg, "group")), "page")) {
            e.held.append(a, .{ .call = call, .from = a.dupe(u8, id) catch oom(), .raw = a.dupe(u8, raw) catch oom() }) catch oom();
            return;
        }
        return answerCount(call, send(e, ctx, arg, raw));
    }
    if (std.mem.startsWith(u8, op, "storage.")) return storage(e, call, op[8..], arg);
    if (eq(op, "inject")) {
        const path = decoded(text(get(arg, "path"))) orelse return call.fail("bad path");
        defer a.free(path);
        const js = packaged(e.dir, path) orelse return call.fail("no such file");
        defer c.g_free(js.ptr);
        const z = join(&.{js});
        defer a.free(z);
        const k = a.create(Call) catch oom();
        k.* = call;
        return c.webkit_web_view_evaluate_javascript(v, z, -1, null, null, null, onEvaluated, k);
    }
    // ここから先はブラウザの操作。拡張機能の画面だけが使える
    if (!ctx.page) return call.fail("not available in content scripts");
    if (eq(op, "ready")) {
        if (v != e.view) return call.ok("");
        var o: Out = .empty;
        defer o.deinit(a);
        addStr(&o, e.reason);
        e.reason = "";
        call.ok(o.items);
        return release(e);
    }
    if (eq(op, "size")) return resize(v, call, arg);
    if (eq(op, "tabs.list")) {
        var o: Out = .empty;
        defer o.deinit(a);
        add(&o, "[");
        for (main.app.windows.items) |w| {
            if (w.private) continue;
            for (0..@intCast(c.gtk_notebook_get_n_pages(w.book))) |i| {
                if (o.items.len > 1) add(&o, ",");
                addTab(&o, e, w, c.gtk_notebook_get_nth_page(w.book, @intCast(i)).?);
            }
        }
        add(&o, "]");
        return call.ok(o.items);
    }
    if (eq(op, "tabs.create")) {
        const w = if (truth(get(arg, "window"))) main.Window.open(false) else front() orelse main.Window.open(false);
        const uri = join(&.{if (text(get(arg, "url")).len > 0) text(get(arg, "url")) else address.home});
        defer a.free(uri);
        if (!allowedTarget(uri)) return call.fail("Illegal URL");
        const tab = w.addTab(uri, truth(get(arg, "active")) or c.gtk_notebook_get_n_pages(w.book) == 0);
        if (truth(get(arg, "window"))) c.gtk_window_present(w.gtk);
        closePopup();
        var o: Out = .empty;
        defer o.deinit(a);
        addTab(&o, e, w, tab);
        return call.ok(o.items);
    }
    if (eq(op, "scripts")) {
        if (e.scripts) |old| old.deinit();
        e.scripts = copy(get(arg, "list"));
        rebuild(null);
        return call.ok("");
    }
    if (eq(op, "menus")) {
        if (e.menus) |old| old.deinit();
        e.menus = copy(get(arg, "list"));
        return call.ok("");
    }
    if (eq(op, "action")) {
        const tab = int(get(arg, "tab"));
        const now = if (front()) |w| w.view() else null;
        if (tab != null and (now == null or tab.? != tabId(now.?))) return call.ok("");
        for ([_]struct { []const u8, *[:0]u8 }{ .{ "title", &e.title }, .{ "text", &e.badge }, .{ "popup", &e.popup } }) |x| {
            const s = get(arg, x[0]) orelse continue;
            a.free(x[1].*);
            x[1].* = join(&.{text(s)});
        }
        return call.ok("");
    }
    if (eq(op, "options")) {
        call.ok("");
        return openOptions(e);
    }
    if (eq(op, "popup")) {
        call.ok("");
        if (front()) |w| activate(w, e);
        return;
    }
    if (eq(op, "reload")) {
        call.ok("");
        _ = c.g_timeout_add(100, restart, e);
        return;
    }
    if (eq(op, "download")) {
        const uri = join(&.{text(get(arg, "url"))});
        defer a.free(uri);
        if (!address.isWeb(uri)) return call.fail("Illegal URL");
        c.g_object_unref(c.webkit_web_view_download_uri(v, uri));
        return call.ok("");
    }
    if (eq(op, "notify")) {
        const title = join(&.{ text(get(arg, "title")), " — ", e.name });
        defer a.free(title);
        const body = join(&.{text(get(arg, "body"))});
        defer a.free(body);
        const n = c.g_notification_new(title);
        c.g_notification_set_body(n, body);
        c.g_application_send_notification(main.app.gtk, null, n);
        c.g_object_unref(n);
        return call.ok("");
    }
    if (eq(op, "capture")) {
        const tab = if (front()) |w| w.view() else null;
        const uri = std.mem.span(c.webkit_web_view_get_uri(tab orelse return call.fail("no tab")) orelse "");
        if (!address.isWeb(uri) or !(e.reaches(uri) or e.may("activeTab"))) return call.fail("Missing host permission for the tab");
        const k = a.create(Call) catch oom();
        k.* = call;
        return c.webkit_web_view_get_snapshot(tab.?, 0, 0, null, onSnapshot, k);
    }
    const tab = tabById(int(get(arg, "tab")) orelse -1) orelse return call.fail("Invalid tab ID");
    if (eq(op, "exec")) return exec(e, call, tab.view, arg);
    if (eq(op, "tabs.reload")) {
        c.webkit_web_view_reload(tab.view);
    } else if (eq(op, "tabs.remove")) {
        tab.win.closeTab(tab.view);
    } else if (eq(op, "tabs.update")) {
        const uri = join(&.{text(get(arg, "url"))});
        defer a.free(uri);
        if (uri.len > 0) {
            if (!allowedTarget(uri)) return call.fail("Illegal URL");
            c.webkit_web_view_load_uri(tab.view, uri);
        }
        if (truth(get(arg, "active"))) c.gtk_notebook_set_current_page(tab.win.book, c.gtk_notebook_page_num(tab.win.book, tab.view));
    } else return call.fail("unknown operation");
    call.ok("");
}

/// 拡張機能に開かせてよい宛先。手元のファイルや kagari の画面は開かせない。
fn allowedTarget(uri: []const u8) bool {
    return address.isWeb(uri) or eq(uri, "about:blank") or eq(uri, address.home) or std.mem.startsWith(u8, uri, scheme ++ "://");
}

fn copy(v: ?Value) ?std.json.Parsed(Value) {
    // 要求の JSON は返事の後で消えるので、文字列に戻して読み直す
    const s = std.json.Stringify.valueAlloc(a, v orelse return null, .{}) catch oom();
    defer a.free(s);
    return std.json.parseFromSlice(Value, a, s, .{ .allocate = .alloc_always }) catch null;
}

fn answerCount(call: Call, n: usize) void {
    var o: Out = .empty;
    defer o.deinit(a);
    addNum(&o, @intCast(n));
    call.ok(o.items);
}

fn release(e: *Ext) void {
    e.ready = true;
    var held = e.held;
    e.held = .empty;
    defer held.deinit(a);
    for (held.items) |h| {
        const from = find(h.from);
        if (from) |x| {
            const to = std.json.parseFromSlice(Value, a, "{\"group\":\"page\"}", .{}) catch oom();
            defer to.deinit();
            answerCount(h.call, send(e, x, to.value, h.raw));
        } else h.call.fail("sender is gone");
        a.free(h.from);
        a.free(h.raw);
    }
}

fn send(e: *Ext, from: *Context, to: ?Value, raw: []const u8) usize {
    var o: Out = .empty;
    defer o.deinit(a);
    add(&o, "{\"f\":{\"ctx\":");
    addStr(&o, from.id);
    if (main.windowOf(from.view)) |w| {
        add(&o, ",\"tab\":");
        addTab(&o, e, w, from.view);
    }
    add(&o, "},\"m\":");
    add(&o, raw);
    add(&o, "}");
    var n: usize = 0;
    const group = text(get(to, "group"));
    const one = text(get(to, "ctx"));
    const tab = int(get(to, "tab"));
    const frame = int(get(to, "frame"));
    var i: usize = 0;
    while (i < contexts.items.len) : (i += 1) {
        const x = contexts.items[i];
        if (x.ext != e or x == from) continue;
        const hit = if (one.len > 0) eq(x.id, one) else if (tab) |t| !x.page and tabId(x.view) == t and (frame == null or frame.? == x.frame) else eq(group, "all") or (eq(group, "page") and x.page);
        if (!hit) continue;
        n += 1;
        push(x, o.items);
    }
    return n;
}

fn push(x: *Context, event: []const u8) void {
    if (x.queue.items.len > 0) add(&x.queue, ",");
    add(&x.queue, event);
    flush(x);
}

fn flush(x: *Context) void {
    if (x.queue.items.len == 0) return;
    const call = x.call orelse return;
    x.call = null;
    const s = join(&.{ "[", x.queue.items, "]" });
    defer a.free(s);
    x.queue.clearRetainingCapacity();
    call.ok(s);
}

/// kagari 自身からの出来事を、拡張機能の画面へ送る。
fn emit(e: *Ext, json: []const u8) void {
    const s = join(&.{ "{\"f\":{},\"m\":", json, "}" });
    defer a.free(s);
    for (contexts.items) |x| if (x.ext == e and x.page) push(x, s);
}

fn drop(x: *Context) void {
    for (contexts.items, 0..) |y, i| if (x == y) {
        _ = contexts.orderedRemove(i);
        break;
    };
    if (x.call) |k| k.end();
    var o: Out = .empty;
    defer o.deinit(a);
    add(&o, "{\"f\":{},\"m\":{\"t\":\"gone\",\"ctx\":");
    addStr(&o, x.id);
    add(&o, "}}");
    for (contexts.items) |y| if (y.ext == x.ext) push(y, o.items);
    x.queue.deinit(a);
    a.free(x.id);
    a.destroy(x);
}

/// ビューのページが変わったか閉じたので、そこにあった実行環境を忘れる。
fn forget(v: c.Ptr) void {
    var i: usize = 0;
    while (i < contexts.items.len) {
        if (contexts.items[i].view == v) drop(contexts.items[i]) else i += 1;
    }
}

// ---------------------------------------------------------------------------
// 保存。項目ごとに 1 ファイルで、1 行目が名前、残りが値の JSON
// shortcut: 読み書きは画面の処理を止めて行う。数十 MB を頻繁に書く拡張機能で引っかかるなら非同期にする

fn storage(e: *Ext, call: Call, op: []const u8, arg: ?Value) void {
    const area = text(get(arg, "area"));
    const dir = if (eq(area, "session"))
        join(&.{ main.app.cache_dir, "/extension-session/", e.uuid })
    else if (eq(area, "local") or eq(area, "sync")) join(&.{ e.dir, "/", area }) else return call.fail("unknown storage area");
    defer a.free(dir);
    _ = c.g_mkdir_with_parents(dir, 0o700);
    var o: Out = .empty;
    defer o.deinit(a);
    add(&o, "{");
    if (eq(op, "set")) {
        for (items(get(arg, "list"))) |kv| {
            const pair = items(kv);
            if (pair.len != 2) continue;
            const path = keyPath(dir, text(pair[0]));
            defer a.free(path);
            addItem(&o, path);
            var line: Out = .empty;
            defer line.deinit(a);
            addStr(&line, text(pair[0]));
            add(&line, "\n");
            add(&line, text(pair[1]));
            if (!write(path, line.items)) return call.fail("could not write storage");
        }
    } else {
        const removing = eq(op, "remove");
        if (get(arg, "keys")) |keys| {
            for (items(keys)) |k| {
                const path = keyPath(dir, text(k));
                defer a.free(path);
                addItem(&o, path);
                if (removing) _ = c.g_unlink(path);
            }
        } else if (c.g_dir_open(dir, 0, null)) |d| {
            defer c.g_dir_close(d);
            while (c.g_dir_read_name(d)) |n| {
                if (!std.mem.endsWith(u8, std.mem.span(n), ".json")) continue;
                const path = join(&.{ dir, "/", std.mem.span(n) });
                defer a.free(path);
                addItem(&o, path);
                if (removing) _ = c.g_unlink(path);
            }
        }
    }
    add(&o, "}");
    call.ok(o.items);
}

fn keyPath(dir: []const u8, key: []const u8) [:0]u8 {
    var b: [40]u8 = undefined;
    const name = std.fmt.bufPrint(&b, "/{x:0>16}{x:0>16}.json", .{ std.hash.Wyhash.hash(1, key), std.hash.Wyhash.hash(2, key) }) catch unreachable;
    return join(&.{ dir, name });
}

fn addItem(o: *Out, path: c.Str) void {
    const s = read(path) orelse return;
    defer c.g_free(s.ptr);
    const i = std.mem.indexOfScalar(u8, s, '\n') orelse return;
    if (o.items.len > 1) add(o, ",");
    add(o, s[0..i]);
    add(o, ":");
    add(o, s[i + 1 ..]);
}

// ---------------------------------------------------------------------------
// タブ

fn front() ?*Window {
    const active = c.gtk_application_get_active_window(main.app.gtk);
    var any: ?*Window = null;
    for (main.app.windows.items) |w| {
        if (w.private) continue;
        if (active == w.gtk) return w;
        any = w;
    }
    return any;
}

fn tabId(v: c.Ptr) i64 {
    return if (c.g_object_get_data(v, "id")) |p| @intCast(@intFromPtr(p)) else -1;
}

const Tab = struct { win: *Window, view: c.Ptr };

fn tabById(id: i64) ?Tab {
    for (main.app.windows.items) |w| {
        if (w.private) continue;
        for (0..@intCast(c.gtk_notebook_get_n_pages(w.book))) |i| {
            const v = c.gtk_notebook_get_nth_page(w.book, @intCast(i)).?;
            if (tabId(v) == id) return .{ .win = w, .view = v };
        }
    }
    return null;
}

fn windowId(w: *Window) i64 {
    if (c.g_object_get_data(w.gtk, "id") == null) {
        c.g_object_set_data(w.gtk, "id", @ptrFromInt(next_id));
        next_id += 1;
    }
    return tabId(w.gtk);
}

fn addTab(o: *Out, e: *Ext, w: *Window, v: c.Ptr) void {
    const uri = std.mem.span(main.uriOf(v) orelse "about:blank");
    const active = w.view() == v;
    const flag = [_][]const u8{ "false", "true" };
    add(o, "{\"id\":");
    addNum(o, tabId(v));
    add(o, ",\"windowId\":");
    addNum(o, windowId(w));
    add(o, ",\"index\":");
    addNum(o, c.gtk_notebook_page_num(w.book, v));
    add(o, ",\"active\":");
    add(o, flag[@intFromBool(active)]);
    add(o, ",\"highlighted\":");
    add(o, flag[@intFromBool(active)]);
    add(o, ",\"focused\":");
    add(o, flag[@intFromBool(front() == w)]);
    add(o, ",\"pinned\":false,\"incognito\":false,\"hidden\":false,\"discarded\":false,\"cookieStoreId\":\"firefox-default\",\"status\":");
    addStr(o, if (c.webkit_web_view_is_loading(v) != 0) "loading" else "complete");
    add(o, ",\"width\":");
    addNum(o, c.gtk_widget_get_width(v));
    const own = std.mem.startsWith(u8, uri, scheme ++ "://") and std.mem.indexOf(u8, uri, e.uuid) != null;
    if (e.may("tabs") or own or e.reaches(uri) or (active and e.may("activeTab"))) {
        add(o, ",\"url\":");
        addStr(o, uri);
        add(o, ",\"title\":");
        addStr(o, if (c.webkit_web_view_get_title(v)) |t| std.mem.span(t) else "");
    }
    add(o, "}");
}

fn tabEvent(w: *Window, v: c.Ptr, before: []const u8, after: []const u8) void {
    if (w.private) return;
    for (all.items) |e| {
        var o: Out = .empty;
        defer o.deinit(a);
        add(&o, before);
        addTab(&o, e, w, v);
        add(&o, after);
        emit(e, o.items);
    }
}

pub fn created(w: *Window, v: c.Ptr) void {
    tabEvent(w, v, "{\"t\":\"ev\",\"n\":\"tabs.onCreated\",\"a\":[", "]}");
}

pub fn removed(w: *Window, v: c.Ptr) void {
    forget(v);
    var o: Out = .empty;
    defer o.deinit(a);
    if (w.private) return;
    add(&o, "{\"t\":\"ev\",\"n\":\"tabs.onRemoved\",\"a\":[");
    addNum(&o, tabId(v));
    add(&o, ",{\"windowId\":");
    addNum(&o, windowId(w));
    add(&o, ",\"isWindowClosing\":false}]}");
    for (all.items) |e| emit(e, o.items);
}

pub fn switched(w: *Window, v: c.Ptr) void {
    if (w.private) return;
    var o: Out = .empty;
    defer o.deinit(a);
    add(&o, "{\"t\":\"ev\",\"n\":\"tabs.onActivated\",\"a\":[{\"tabId\":");
    addNum(&o, tabId(v));
    add(&o, ",\"windowId\":");
    addNum(&o, windowId(w));
    add(&o, "}]}");
    for (all.items) |e| emit(e, o.items);
}

/// step は WebKitLoadEvent。9 は題名の変化。
pub fn navigated(w: *Window, v: c.Ptr, step: c_int) void {
    if (step == 2) forget(v);
    if (step == 1) return;
    var b: [40]u8 = undefined;
    tabEvent(w, v, std.fmt.bufPrint(&b, "{{\"t\":\"nav\",\"step\":{d},\"tab\":", .{step}) catch unreachable, "}");
}

// ---------------------------------------------------------------------------
// ページでの実行

fn exec(e: *Ext, call: Call, v: c.Ptr, arg: ?Value) void {
    const uri = std.mem.span(c.webkit_web_view_get_uri(v) orelse "");
    // activeTab は、前面のタブにだけ効く
    const active = if (front()) |w| w.view() == v else false;
    if (!(address.isWeb(uri) or std.mem.startsWith(u8, uri, "file:")) or !(e.reaches(uri) or (active and e.may("activeTab")))) return call.fail("Missing host permission for the tab");
    const in_page = truth(get(arg, "main"));
    const world: ?c.Str = if (in_page) null else e.uuid;
    const code = join(&.{ if (in_page) "" else e.shim, text(get(arg, "code")) });
    defer a.free(code);
    const k = a.create(Call) catch oom();
    k.* = call;
    if (truth(get(arg, "call"))) {
        c.webkit_web_view_call_async_javascript_function(v, code, -1, null, world, null, null, onCalled, k);
    } else {
        c.webkit_web_view_evaluate_javascript(v, code, -1, world, null, null, onEvaluated, k);
    }
}

fn onCalled(v: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    var err: ?*c.GError = null;
    finishExec(c.webkit_web_view_call_async_javascript_function_finish(v.?, r, &err), err, data);
}
fn onEvaluated(v: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    var err: ?*c.GError = null;
    finishExec(c.webkit_web_view_evaluate_javascript_finish(v.?, r, &err), err, data);
}
fn finishExec(value: c.Opt, err: ?*c.GError, data: c.Opt) void {
    const k: *Call = @ptrCast(@alignCast(data.?));
    defer a.destroy(k);
    const x = value orelse {
        defer if (err) |g| c.g_error_free(g);
        // 結果を JSON にできないだけなら、実行は済んでいる
        if (err) |g| if (g.code == 601) return k.ok("");
        return k.fail(if (err) |g| std.mem.span(g.message) else "script failed");
    };
    defer c.g_object_unref(x);
    const s = c.jsc_value_to_json(x, 0) orelse return k.ok("");
    defer c.g_free(s);
    k.ok(std.mem.span(s));
}

fn onSnapshot(v: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    const k: *Call = @ptrCast(@alignCast(data.?));
    defer a.destroy(k);
    const t = c.webkit_web_view_get_snapshot_finish(v.?, r, null) orelse return k.fail("could not capture the tab");
    defer c.g_object_unref(t);
    const png = c.gdk_texture_save_to_png_bytes(t);
    defer c.g_bytes_unref(png);
    var n: usize = 0;
    const p = c.g_bytes_get_data(png, &n) orelse return k.fail("could not capture the tab");
    const b = c.g_base64_encode(p, n);
    defer c.g_free(b);
    const s = join(&.{ "\"data:image/png;base64,", std.mem.span(b), "\"" });
    defer a.free(s);
    k.ok(s);
}

// ---------------------------------------------------------------------------
// moz-extension:// のファイル

// サイトに推測されないよう、宛先は追加のたびに作る乱数にしている (Firefox と同じ)
pub fn onScheme(req: c.Ptr, _: c.Opt) callconv(.c) void {
    const uri = std.mem.span(c.webkit_uri_scheme_request_get_uri(req));
    const rest = uri[scheme.len + 3 ..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const end = std.mem.indexOfAnyPos(u8, rest, slash, "?#") orelse rest.len;
    const e = for (all.items) |x| {
        if (eq(x.uuid, rest[0..slash])) break x;
    } else return missing(req);
    const path = decoded(rest[slash..end]) orelse return missing(req);
    defer a.free(path);

    const made = eq(path, "/_generated_background_page.html");
    const raw: ?[]u8 = if (made) null else packaged(e.dir, path) orelse return missing(req);
    defer if (raw) |x| c.g_free(x.ptr);
    const kind = mime(path);
    var body: []const u8 = raw orelse "";
    var own: ?[:0]u8 = null;
    defer if (own) |x| a.free(x);
    if (made) own = backgroundHtml(e) else if (std.mem.startsWith(u8, std.mem.span(kind), "text/css")) own = localCss(e, body);
    if (own) |x| body = x;

    const bytes = c.g_bytes_new(body.ptr, body.len);
    defer c.g_bytes_unref(bytes);
    const stream = c.g_memory_input_stream_new_from_bytes(bytes);
    defer c.g_object_unref(stream);
    const resp = c.webkit_uri_scheme_response_new(stream, @intCast(body.len));
    defer c.g_object_unref(resp);
    c.webkit_uri_scheme_response_set_status(resp, 200, null);
    c.webkit_uri_scheme_response_set_content_type(resp, kind);
    const h = c.soup_message_headers_new(1);
    c.soup_message_headers_append(h, "Content-Type", kind);
    c.soup_message_headers_append(h, "Access-Control-Allow-Origin", "*");
    if (std.mem.startsWith(u8, std.mem.span(kind), "text/html")) {
        const csp = get(e.manifest, "content_security_policy");
        const s = if (csp != null and csp.? == .object) text(get(csp, "extension_pages")) else text(csp);
        const z = join(&.{if (s.len > 0) s else "script-src 'self' 'wasm-unsafe-eval'; object-src 'self'"});
        defer a.free(z);
        c.soup_message_headers_append(h, "Content-Security-Policy", z);
    }
    c.webkit_uri_scheme_response_set_http_headers(resp, h);
    c.webkit_uri_scheme_request_finish_with_response(req, resp);
}

fn missing(req: c.Ptr) void {
    var e: ?*c.GError = null;
    c.g_set_error_literal(&e, c.g_io_error_quark(), 1, "拡張機能にこのファイルはありません");
    c.webkit_uri_scheme_request_finish_error(req, e.?);
    c.g_error_free(e.?);
}

fn backgroundHtml(e: *Ext) [:0]u8 {
    const bg = get(e.manifest, "background");
    const kind = if (eq(text(get(bg, "type")), "module")) " type=\"module\"" else "";
    var o: Out = .empty;
    defer o.deinit(a);
    add(&o, "<!doctype html><meta charset=\"utf-8\">");
    const list = items(get(bg, "scripts"));
    if (list.len == 0) addTag(&o, kind, text(get(bg, "service_worker")));
    for (list) |s| addTag(&o, kind, text(s));
    return join(&.{o.items});
}

fn addTag(o: *Out, kind: []const u8, path: []const u8) void {
    add(o, "<script");
    add(o, kind);
    add(o, " src=\"/");
    for (std.mem.trimStart(u8, path, "/")) |ch| switch (ch) {
        '"' => add(o, "&quot;"),
        '&' => add(o, "&amp;"),
        else => o.append(a, ch) catch oom(),
    };
    add(o, "\"></script>");
}

fn mime(path: []const u8) c.Str {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return "application/octet-stream";
    const map = [_]struct { []const u8, c.Str }{
        .{ "html", "text/html; charset=utf-8" },      .{ "htm", "text/html; charset=utf-8" },  .{ "js", "text/javascript; charset=utf-8" },
        .{ "mjs", "text/javascript; charset=utf-8" }, .{ "css", "text/css; charset=utf-8" },   .{ "json", "application/json" },
        .{ "map", "application/json" },               .{ "svg", "image/svg+xml" },             .{ "png", "image/png" },
        .{ "jpg", "image/jpeg" },                     .{ "jpeg", "image/jpeg" },               .{ "gif", "image/gif" },
        .{ "webp", "image/webp" },                    .{ "ico", "image/x-icon" },              .{ "woff", "font/woff" },
        .{ "woff2", "font/woff2" },                   .{ "ttf", "font/ttf" },                  .{ "otf", "font/otf" },
        .{ "wasm", "application/wasm" },              .{ "txt", "text/plain; charset=utf-8" }, .{ "mp3", "audio/mpeg" },
        .{ "ogg", "audio/ogg" },                      .{ "wav", "audio/wav" },                 .{ "mp4", "video/mp4" },
        .{ "webm", "video/webm" },
    };
    for (map) |m| if (std.ascii.eqlIgnoreCase(path[dot + 1 ..], m[0])) return m[1];
    return "application/octet-stream";
}

// ---------------------------------------------------------------------------
// 追加と削除

const Install = struct { win: *Window, dir: [:0]u8, quiet: bool };

/// .xpi を仮の場所に広げ、内容を見せてから追加する。
pub fn install(w: *Window, xpi: [:0]const u8) void {
    const name = randomId();
    defer a.free(name);
    const dir = join(&.{ root, "/.", name });
    const pkg = join(&.{ dir, "/pkg" });
    defer a.free(pkg);
    _ = c.g_mkdir_with_parents(pkg, 0o700);
    const tool = c.g_find_program_in_path("bsdtar") orelse c.g_find_program_in_path("unzip") orelse {
        a.free(dir);
        return w.say("拡張機能を開くには bsdtar か unzip が必要です");
    };
    defer c.g_free(tool);
    const argv: [7]?c.Str = if (std.mem.endsWith(u8, std.mem.span(tool), "bsdtar"))
        .{ tool, "-xf", xpi, "-C", pkg, null, null }
    else
        .{ tool, "-q", "-o", xpi, "-d", pkg, null };
    const p = c.g_subprocess_newv(&argv, 0, null) orelse {
        a.free(dir);
        return w.say("拡張機能のファイルを開けませんでした");
    };
    const x = a.create(Install) catch oom();
    x.* = .{ .win = w, .dir = dir, .quiet = false };
    c.g_subprocess_wait_async(p, null, onUnpacked, x);
}

fn cancel(x: *Install, message: []const u8) void {
    deleteTree(x.dir);
    if (message.len > 0) if (Window.alive(x.win)) |w| w.sayFor(message, 0);
    a.free(x.dir);
    a.destroy(x);
}

fn onUnpacked(p: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    const x: *Install = @ptrCast(@alignCast(data.?));
    _ = c.g_subprocess_wait_finish(p.?, r, null);
    const good = c.g_subprocess_get_successful(p.?) != 0;
    c.g_object_unref(p.?);
    if (!good) return cancel(x, "拡張機能のファイルを開けませんでした");
    const k = inspect(x.dir) orelse return cancel(x, "拡張機能の manifest.json を読めませんでした");
    const w = Window.alive(x.win) orelse return cancel(x, "");
    const title = join(&.{ "「", k.name, "」を追加しますか？" });
    defer a.free(title);

    var sites: Out = .empty;
    defer sites.deinit(a);
    var every = false;
    var n: usize = 0;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);
    var lists: std.ArrayList(?Value) = .empty;
    defer lists.deinit(a);
    lists.append(a, get(k.manifest, "permissions")) catch oom();
    lists.append(a, get(k.manifest, "host_permissions")) catch oom();
    for (items(get(k.manifest, "content_scripts"))) |s| lists.append(a, get(s, "matches")) catch oom();
    var rewrites = false;
    for (lists.items) |l| for (items(l)) |v| {
        const s = text(v);
        if (std.mem.startsWith(u8, s, "webRequestBlocking") or std.mem.startsWith(u8, s, "declarativeNetRequest")) rewrites = true;
        const at = std.mem.indexOf(u8, s, "://");
        if (eq(s, "<all_urls>") or (at != null and std.mem.startsWith(u8, s[at.? + 3 ..], "*/"))) every = true;
        const from = (at orelse continue) + 3;
        const host = s[from .. std.mem.indexOfScalarPos(u8, s, from, '/') orelse s.len];
        if (seen.contains(host)) continue;
        seen.put(a, host, {}) catch oom();
        n += 1;
        if (n > 6) continue;
        if (n > 1) add(&sites, "、");
        add(&sites, host);
    };
    const detail = join(&.{
        if (every) "すべてのサイトで、表示内容と入力内容を読み書きできるようになります。" else if (n > 0) "次のサイトで、表示内容と入力内容を読み書きできるようになります: " else "特定のサイトへの常時のアクセスは求めていません。",
        if (every) "" else sites.items,
        if (!every and n > 6) " ほか" else "",
        "\n\n信頼できる入手元のものだけを追加してください。",
        if (rewrites) "\n\nこの拡張機能は通信の遮断や書き換えを使います。kagari ではその部分が働きません。" else "",
    });
    defer a.free(detail);
    main.ask(w, title, detail, "追加", onInstallAnswer, x);
}

fn onInstallAnswer(dialog: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    const x: *Install = @ptrCast(@alignCast(data.?));
    if (c.gtk_alert_dialog_choose_finish(dialog.?, r, null) != 1) return cancel(x, "");
    const e = adopt(x.dir) orelse return cancel(x, "拡張機能を保存できませんでした");
    const s = join(&.{ e.name, " を追加しました。開いているページでは、再読み込みすると働きます。" });
    defer a.free(s);
    cancel(x, s);
}

/// 仮の場所にある拡張機能を登録する。同じものがあれば、保存データを残して入れ替える。
fn adopt(staged: []const u8) ?*Ext {
    const k = inspect(staged) orelse return null;
    var uuid: ?[:0]const u8 = null;
    for (all.items, 0..) |e, i| if (eq(e.id, k.id)) {
        uuid = e.uuid;
        _ = all.orderedRemove(i);
        stop(e);
        break;
    };
    const updating = uuid != null;
    const name = uuid orelse randomId();
    const dir = join(&.{ root, "/", name });
    _ = c.g_mkdir_with_parents(dir, 0o700);
    const from = join(&.{ staged, "/pkg" });
    defer a.free(from);
    const to = join(&.{ dir, "/pkg" });
    defer a.free(to);
    deleteTree(to);
    if (rename(from, to) != 0) return null;
    const e = load(dir, name, if (updating) "update" else "install") orelse return null;
    rebuild(e);
    run(e);
    return e;
}

fn restart(data: c.Opt) callconv(.c) c_int {
    const e: *Ext = @ptrCast(@alignCast(data.?));
    if (std.mem.indexOfScalar(*Ext, all.items, e) == null) return 0;
    stop(e);
    run(e);
    return 0;
}

const Removal = struct { win: *Window, ext: *Ext };

fn askRemove(w: *Window, e: *Ext) void {
    const x = a.create(Removal) catch oom();
    x.* = .{ .win = w, .ext = e };
    const title = join(&.{ "「", e.name, "」を削除しますか？" });
    defer a.free(title);
    main.ask(w, title, "この拡張機能の設定と保存データも消えます。", "削除", onRemoveAnswer, x);
}

fn onRemoveAnswer(dialog: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    const x: *Removal = @ptrCast(@alignCast(data.?));
    defer a.destroy(x);
    if (c.gtk_alert_dialog_choose_finish(dialog.?, r, null) != 1) return;
    const i = std.mem.indexOfScalar(*Ext, all.items, x.ext) orelse return;
    _ = all.orderedRemove(i);
    stop(x.ext);
    rebuild(null);
    deleteTree(x.ext.dir);
    if (Window.alive(x.win)) |w| w.say("拡張機能を削除しました");
}

// ---------------------------------------------------------------------------
// 右クリックメニュー

const Hit = struct { ext: *Ext, view: c.Ptr, id: []u8, link: []u8, src: []u8 };

pub fn onContextMenu(v: c.Ptr, menu: c.Ptr, hit: c.Ptr, _: c.Opt) callconv(.c) c_int {
    const w = main.windowOf(v) orelse return 0;
    if (w.private) return 0;
    const link = std.mem.span(c.webkit_hit_test_result_get_link_uri(hit) orelse "");
    const image = std.mem.span(c.webkit_hit_test_result_get_image_uri(hit) orelse "");
    const selected = c.webkit_hit_test_result_context_is_selection(hit) != 0;
    const editable = c.webkit_hit_test_result_context_is_editable(hit) != 0;
    var first = true;
    for (all.items) |e| {
        const list = e.menus orelse continue;
        for (items(list.value)) |m| {
            const fits = for (items(get(m, "contexts"))) |k| {
                const s = text(k);
                if (eq(s, "all") or (eq(s, "link") and link.len > 0) or (eq(s, "image") and image.len > 0) or (eq(s, "selection") and selected) or (eq(s, "editable") and editable) or
                    (eq(s, "page") and link.len == 0 and image.len == 0 and !selected and !editable)) break true;
            } else false;
            if (!fits) continue;
            const h = a.create(Hit) catch oom();
            h.* = .{ .ext = e, .view = v, .id = a.dupe(u8, text(get(m, "id"))) catch oom(), .link = a.dupe(u8, link) catch oom(), .src = a.dupe(u8, image) catch oom() };
            const act = c.g_simple_action_new("extension", null);
            _ = c.g_signal_connect_data(act, "activate", &onMenuItem, h, &dropHit, 0);
            const title = join(&.{ text(get(m, "title")), " — ", e.name });
            defer a.free(title);
            if (first) c.webkit_context_menu_append(menu, c.webkit_context_menu_item_new_separator());
            first = false;
            c.webkit_context_menu_append(menu, c.webkit_context_menu_item_new_from_gaction(act, title, null));
            c.g_object_unref(act);
        }
    }
    return 0;
}

fn dropHit(data: c.Opt, _: c.Opt) callconv(.c) void {
    const h: *Hit = @ptrCast(@alignCast(data.?));
    for ([_][]u8{ h.id, h.link, h.src }) |s| a.free(s);
    a.destroy(h);
}

const Clicked = struct { ext: *Ext, view: c.Ptr, info: Out };

fn onMenuItem(_: c.Ptr, _: c.Opt, data: c.Opt) callconv(.c) void {
    const h: *Hit = @ptrCast(@alignCast(data.?));
    const k = a.create(Clicked) catch oom();
    k.* = .{ .ext = h.ext, .view = c.g_object_ref(h.view), .info = .empty };
    const o = &k.info;
    add(o, "{\"t\":\"menu\",\"info\":{\"menuItemId\":");
    addStr(o, h.id);
    add(o, ",\"frameId\":0,\"modifiers\":[]");
    if (h.link.len > 0) {
        add(o, ",\"linkUrl\":");
        addStr(o, h.link);
    }
    if (h.src.len > 0) {
        add(o, ",\"mediaType\":\"image\",\"srcUrl\":");
        addStr(o, h.src);
    }
    add(o, ",\"pageUrl\":");
    addStr(o, std.mem.span(c.webkit_web_view_get_uri(h.view) orelse ""));
    // 題名の {% n %} などは置き換えない。選択中の文字はページに尋ねる
    c.webkit_web_view_evaluate_javascript(h.view, "String(getSelection())", -1, "kagari", null, null, onSelection, k);
}

fn onSelection(v: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    const k: *Clicked = @ptrCast(@alignCast(data.?));
    defer {
        c.g_object_unref(k.view);
        k.info.deinit(a);
        a.destroy(k);
    }
    if (c.webkit_web_view_evaluate_javascript_finish(v.?, r, null)) |x| {
        defer c.g_object_unref(x);
        const s = c.jsc_value_to_string(x);
        defer c.g_free(s);
        if (s[0] != 0) {
            add(&k.info, ",\"selectionText\":");
            addStr(&k.info, std.mem.span(s));
        }
    }
    add(&k.info, "},\"tab\":");
    const w = main.windowOf(k.view) orelse return;
    addTab(&k.info, k.ext, w, k.view);
    add(&k.info, "}");
    emit(k.ext, k.info.items);
}

// ---------------------------------------------------------------------------
// 一覧とポップアップ

const Panel = struct { win: *Window, popover: c.Ptr, view: c.Opt = null };
var panel: ?*Panel = null;

fn openPopover(w: *Window) *Panel {
    closePopup();
    const p = a.create(Panel) catch oom();
    p.* = .{ .win = w, .popover = c.gtk_popover_new() };
    c.gtk_widget_set_parent(p.popover, w.extensions);
    c.gtk_popover_set_position(p.popover, 1);
    c.connect(p.popover, "closed", &onClosed, p);
    panel = p;
    return p;
}

pub fn closePopup() void {
    if (panel) |p| c.gtk_popover_popdown(p.popover);
}

fn onClosed(_: c.Ptr, data: c.Opt) callconv(.c) void {
    const p: *Panel = @ptrCast(@alignCast(data.?));
    if (panel == p) panel = null;
    // 押されたボタンの処理が残っているので、少し後で片付ける
    _ = c.g_timeout_add(200, freePanel, p);
}

fn freePanel(data: c.Opt) callconv(.c) c_int {
    const p: *Panel = @ptrCast(@alignCast(data.?));
    if (p.view) |v| forget(v);
    if (Window.alive(p.win) != null) c.gtk_widget_unparent(p.popover);
    if (p.view) |v| c.g_object_unref(v);
    a.destroy(p);
    return 0;
}

/// ウィンドウを閉じる前に、そこに付いた画面を外す。
pub fn windowClosing(w: *Window) void {
    const p = panel orelse return;
    if (p.win != w) return;
    panel = null;
    if (p.view) |v| forget(v);
    _ = c.g_signal_handlers_disconnect_matched(p.popover, 1 << 4, 0, 0, null, null, p);
    c.gtk_widget_unparent(p.popover);
    if (p.view) |v| c.g_object_unref(v);
    a.destroy(p);
}

fn button(label: c.Str, cb: c.Callback, data: c.Opt) c.Ptr {
    const b = c.gtk_button_new_with_label(label);
    c.gtk_button_set_has_frame(b, 0);
    c.connect(b, "clicked", cb, data);
    return b;
}

pub fn openPanel(w: *Window) void {
    if (w.private) return w.say("プライベートウィンドウでは拡張機能は動きません");
    const p = openPopover(w);
    const box = c.gtk_box_new(1, 4);
    for (all.items) |e| {
        const row = c.gtk_box_new(0, 6);
        const b = c.gtk_button_new();
        const inner = c.gtk_box_new(0, 10);
        c.gtk_box_append(inner, iconOf(e.icon));
        const label = if (e.badge.len > 0) join(&.{ e.name, "  (", e.badge, ")" }) else join(&.{e.name});
        defer a.free(label);
        const l = c.gtk_label_new(label);
        c.gtk_label_set_xalign(l, 0);
        c.gtk_label_set_ellipsize(l, 3);
        c.gtk_label_set_max_width_chars(l, 34);
        c.gtk_box_append(inner, l);
        c.gtk_button_set_child(b, inner);
        c.gtk_button_set_has_frame(b, 0);
        c.gtk_widget_set_hexpand(b, 1);
        c.gtk_widget_set_tooltip_text(b, e.title);
        c.connect(b, "clicked", &onRow, e);
        c.gtk_box_append(row, b);
        if (optionsPath(e).len > 0) c.gtk_box_append(row, button("設定", &onRowOptions, e));
        c.gtk_box_append(row, button("削除", &onRowRemove, e));
        c.gtk_box_append(box, row);
    }
    if (all.items.len == 0) {
        const l = c.gtk_label_new("拡張機能はまだありません");
        c.gtk_widget_add_css_class(l, "dim-label");
        c.gtk_box_append(box, l);
    }
    const uri = std.mem.span(if (w.view()) |v| c.webkit_web_view_get_uri(v) orelse "" else "");
    if (addonSlug(uri) != null) c.gtk_box_append(box, button("表示中のアドオンを追加", &onAddShown, w));
    c.gtk_box_append(box, button("Firefox に入っているものから追加…", &onShowFirefox, w));
    c.gtk_box_append(box, button("ファイル (.xpi) から追加…", &onPickFile, w));
    c.gtk_popover_set_child(p.popover, box);
    c.gtk_popover_popup(p.popover);
}

/// 拡張機能の印。名前がテーマによって違う (Adwaita と Breeze)。
pub fn symbol(widget: c.Ptr) c.Str {
    const t = c.gtk_icon_theme_get_for_display(c.gtk_widget_get_display(widget));
    return if (c.gtk_icon_theme_has_icon(t, "application-x-addon-symbolic") != 0) "application-x-addon-symbolic" else "extension-symbolic";
}

fn iconOf(path: ?[:0]const u8) c.Ptr {
    const i = if (path) |x| c.gtk_image_new_from_file(x) else c.gtk_image_new();
    if (path == null) c.gtk_image_set_from_icon_name(i, symbol(i));
    c.gtk_image_set_pixel_size(i, 20);
    return i;
}

fn onRow(_: c.Ptr, data: c.Opt) callconv(.c) void {
    const p = panel orelse return;
    activate(p.win, @ptrCast(@alignCast(data.?)));
}
fn onRowOptions(_: c.Ptr, data: c.Opt) callconv(.c) void {
    closePopup();
    openOptions(@ptrCast(@alignCast(data.?)));
}
fn onRowRemove(_: c.Ptr, data: c.Opt) callconv(.c) void {
    const p = panel orelse return;
    const w = p.win;
    closePopup();
    askRemove(w, @ptrCast(@alignCast(data.?)));
}

fn optionsPath(e: *Ext) []const u8 {
    const s = text(get(get(e.manifest, "options_ui"), "page"));
    return if (s.len > 0) s else text(get(e.manifest, "options_page"));
}

fn openOptions(e: *Ext) void {
    const path = optionsPath(e);
    if (path.len == 0) return;
    const w = front() orelse return;
    const uri = e.url(path);
    defer a.free(uri);
    _ = w.addTab(uri, true);
}

/// 拡張機能のボタンが押されたときの動作。
fn activate(w: *Window, e: *Ext) void {
    if (e.popup.len == 0) {
        closePopup();
        return tabEvent1(w, e);
    }
    const p = openPopover(w);
    const v = makeView(e);
    p.view = v;
    c.webkit_web_view_set_background_color(v, &.{ 1, 1, 1, 1 });
    c.connect(v, "close", &onPopupClose, p);
    c.connect(v, "create", &onPopupLink, p);
    c.gtk_widget_set_size_request(v, 380, 480);
    c.gtk_widget_add_css_class(p.popover, "extension");
    c.gtk_popover_set_child(p.popover, v);
    c.webkit_web_view_load_uri(v, e.popup);
    c.gtk_popover_popup(p.popover);
    _ = c.gtk_widget_grab_focus(v);
}

fn tabEvent1(w: *Window, e: *Ext) void {
    var o: Out = .empty;
    defer o.deinit(a);
    add(&o, "{\"t\":\"ev\",\"n\":\"action.onClicked\",\"a\":[");
    addTab(&o, e, w, w.view() orelse return);
    add(&o, ",{\"button\":0,\"modifiers\":[]}]}");
    emit(e, o.items);
}

fn onPopupClose(_: c.Ptr, _: c.Opt) callconv(.c) void {
    closePopup();
}

fn onPopupLink(_: c.Ptr, action: c.Ptr, data: c.Opt) callconv(.c) c.Opt {
    const p: *Panel = @ptrCast(@alignCast(data.?));
    const uri = c.webkit_uri_request_get_uri(c.webkit_navigation_action_get_request(action));
    if (allowedTarget(std.mem.span(uri))) _ = p.win.addTab(uri, true);
    closePopup();
    return null;
}

fn resize(v: c.Ptr, call: Call, arg: ?Value) void {
    const p = panel;
    if (p != null and p.?.view == v) {
        const x = std.math.clamp(int(get(arg, "w")) orelse 380, 120, 800);
        const y = std.math.clamp(int(get(arg, "h")) orelse 480, 60, 600);
        c.gtk_widget_set_size_request(v, @intCast(x), @intCast(y));
    }
    call.ok("");
}

/// addons.mozilla.org のアドオンのページなら、その名前。
fn addonSlug(uri: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, uri, "https://addons.mozilla.org/")) return null;
    const mark = "/addon/";
    const i = (std.mem.indexOf(u8, uri, mark) orelse return null) + mark.len;
    const end = std.mem.indexOfAnyPos(u8, uri, i, "/?#") orelse uri.len;
    return if (end > i) uri[i..end] else null;
}

test addonSlug {
    try std.testing.expectEqualStrings("ublock-origin", addonSlug("https://addons.mozilla.org/ja/firefox/addon/ublock-origin/?x=1").?);
    try std.testing.expect(addonSlug("https://evil.test/addon/x/") == null);
    try std.testing.expect(addonSlug("https://addons.mozilla.org/ja/firefox/") == null);
}

fn onAddShown(_: c.Ptr, data: c.Opt) callconv(.c) void {
    const w: *Window = @ptrCast(@alignCast(data.?));
    closePopup();
    const v = w.view() orelse return;
    const slug = addonSlug(std.mem.span(c.webkit_web_view_get_uri(v) orelse return)) orelse return;
    const uri = join(&.{ "https://addons.mozilla.org/firefox/downloads/latest/", slug, "/latest.xpi" });
    defer a.free(uri);
    c.g_object_unref(c.webkit_web_view_download_uri(v, uri)); // 終わると main が install を呼ぶ
}

fn onPickFile(_: c.Ptr, data: c.Opt) callconv(.c) void {
    const w: *Window = @ptrCast(@alignCast(data.?));
    closePopup();
    const d = c.gtk_file_dialog_new();
    c.gtk_file_dialog_set_title(d, "拡張機能のファイル (.xpi)");
    c.gtk_file_dialog_open(d, w.gtk, null, onPicked, w);
    c.g_object_unref(d);
}

fn onPicked(d: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    const file = c.gtk_file_dialog_open_finish(d.?, r, null) orelse return;
    defer c.g_object_unref(file);
    const path = c.g_file_get_path(file) orelse return;
    defer c.g_free(path);
    if (Window.alive(data)) |w| install(w, std.mem.span(path));
}

/// Firefox に入っている拡張機能を並べる。読むだけで、Firefox 側は変えない。
fn onShowFirefox(_: c.Ptr, data: c.Opt) callconv(.c) void {
    const w: *Window = @ptrCast(@alignCast(data.?));
    const p = openPopover(w);
    const box = c.gtk_box_new(1, 4);
    var n: usize = 0;
    const home = std.mem.span(c.g_get_home_dir());
    for ([_][]const u8{ "/.config/mozilla/firefox", "/.mozilla/firefox" }) |sub| {
        const base = join(&.{ home, sub });
        defer a.free(base);
        const d = c.g_dir_open(base, 0, null) orelse continue;
        defer c.g_dir_close(d);
        while (c.g_dir_read_name(d)) |profile| {
            const path = join(&.{ base, "/", std.mem.span(profile), "/extensions.json" });
            defer a.free(path);
            const raw = read(path) orelse continue;
            defer c.g_free(raw.ptr);
            const parsed = std.json.parseFromSlice(Value, a, raw, .{}) catch continue;
            defer parsed.deinit();
            for (items(get(parsed.value, "addons"))) |x| {
                const id = text(get(x, "id"));
                if (!eq(text(get(x, "type")), "extension") or !eq(text(get(x, "location")), "app-profile") or std.mem.indexOfScalar(u8, id, '/') != null) continue;
                const have = for (all.items) |e| {
                    if (eq(e.id, id)) break true;
                } else false;
                if (have) continue;
                const xpi = join(&.{ base, "/", std.mem.span(profile), "/extensions/", id, ".xpi" });
                defer a.free(xpi);
                if (!exists(xpi)) continue;
                const label = join(&.{text(get(get(x, "defaultLocale"), "name"))});
                defer a.free(label);
                const b = button(label, &onAddFromFirefox, w);
                c.g_object_set_data_full(b, "xpi", c.g_strdup(xpi), &c.g_free);
                c.gtk_box_append(box, b);
                n += 1;
            }
        }
    }
    if (n == 0) c.gtk_box_append(box, c.gtk_label_new("追加できるものは見つかりませんでした"));
    c.gtk_popover_set_child(p.popover, box);
    c.gtk_popover_popup(p.popover);
}

fn onAddFromFirefox(b: c.Ptr, data: c.Opt) callconv(.c) void {
    const path: c.Str = @ptrCast(c.g_object_get_data(b, "xpi").?);
    const w: *Window = @ptrCast(@alignCast(data.?));
    const z = join(&.{std.mem.span(path)});
    defer a.free(z);
    closePopup();
    install(w, z);
}
