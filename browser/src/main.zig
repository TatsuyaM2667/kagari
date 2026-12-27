//! kagari — WebKitGTK を描画に使うブラウザの本体。
const std = @import("std");
const a = std.heap.c_allocator;

const address = @import("address.zig");
const c = @import("c.zig");
const ext = @import("ext.zig");
const filter = @import("filter.zig");
const pages = @import("pages.zig");
const store = @import("store.zig");
const sync = @import("sync.zig");
const join = store.join;

const app_id = "io.github.kagari.Kagari";

/// Zig の実行時検査に掛かったときは、壊れた状態で続けずにその場で止める。
pub const panic = std.debug.FullPanic(struct {
    fn call(msg: []const u8, _: ?usize) noreturn {
        _ = write(2, "kagari: ", 8);
        _ = write(2, msg.ptr, msg.len);
        _ = write(2, "\n", 1);
        abort();
    }
}.call);
extern fn write(fd: c_int, p: [*]const u8, n: usize) isize;
extern fn abort() noreturn;

fn oom() noreturn {
    @panic("メモリ不足");
}

// ---------------------------------------------------------------------------
// 全体の状態

const App = struct {
    gtk: c.Ptr = undefined,
    session: c.Ptr = undefined,
    settings: c.Ptr = undefined,
    filter: c.Opt = null,
    block_ads: bool = true,
    history: store.Store = undefined,
    bookmarks: store.Store = undefined,
    windows: std.ArrayList(*Window) = .empty,
    closed: std.ArrayList([:0]u8) = .empty, // 閉じたタブの URL
    zooms: std.StringHashMapUnmanaged(f64) = .empty, // サイトごとの拡大率
    data_dir: [:0]u8 = undefined,
    config_dir: [:0]u8 = undefined,
    cache_dir: [:0]u8 = undefined,
};

pub var app: App = .{};

fn now() i64 {
    return @divTrunc(c.g_get_real_time(), 1_000_000);
}

fn onStartup(gtk: c.Ptr, _: c.Opt) callconv(.c) void {
    app.data_dir = join(&.{ std.mem.span(c.g_get_user_data_dir()), "/kagari" });
    app.config_dir = join(&.{ std.mem.span(c.g_get_user_config_dir()), "/kagari" });
    app.cache_dir = join(&.{ std.mem.span(c.g_get_user_cache_dir()), "/kagari" });
    for ([_][:0]u8{ app.data_dir, app.config_dir, app.cache_dir }) |d| _ = c.g_mkdir_with_parents(d, 0o700);

    app.history = .init(a);
    app.bookmarks = .init(a);
    loadHistory();
    readInto(&app.bookmarks, "/bookmarks.tsv");
    if (readFile(app.config_dir, "/adblock-off")) |x| {
        c.g_free(x.ptr);
        app.block_ads = false;
    }
    if (readFile(app.config_dir, "/search")) |x| {
        useSearch(address.trim(x));
        c.g_free(x.ptr);
    }
    loadZooms();

    app.session = c.webkit_network_session_new(app.data_dir, app.cache_dir);
    c.webkit_network_session_set_itp_enabled(app.session, 1);
    const cookies = join(&.{ app.data_dir, "/cookies.sqlite" });
    defer a.free(cookies);
    c.webkit_cookie_manager_set_persistent_storage(c.webkit_network_session_get_cookie_manager(app.session), cookies, 1);
    prepareSession(app.session);

    app.settings = c.webkit_settings_new();
    c.webkit_settings_set_enable_developer_extras(app.settings, 1);
    c.webkit_settings_set_enable_back_forward_navigation_gestures(app.settings, 1);

    const ctx = c.webkit_web_context_get_default();
    const sec = c.webkit_web_context_get_security_manager(ctx);
    c.webkit_web_context_register_uri_scheme(ctx, "kagari", onKagariScheme, null, null);
    c.webkit_security_manager_register_uri_scheme_as_secure(sec, "kagari");
    // Web サイトがこの画面を枠内に表示したり、リンクで開いたりするのを防ぐ
    c.webkit_security_manager_register_uri_scheme_as_display_isolated(sec, "kagari");
    c.webkit_web_context_register_uri_scheme(ctx, ext.scheme, ext.onScheme, null, null);
    c.webkit_security_manager_register_uri_scheme_as_secure(sec, ext.scheme);
    c.webkit_security_manager_register_uri_scheme_as_cors_enabled(sec, ext.scheme);

    loadFilters();
    ext.start();
    sync.start();
    c.gtk_window_set_default_icon_name(app_id);
    for (accels) |x| {
        const keys = [_]?c.Str{ x[1], if (x.len > 2 and x[2][0] != 0) x[2] else null, null };
        c.gtk_application_set_accels_for_action(gtk, x[0], &keys);
    }
}

fn prepareSession(session: c.Ptr) void {
    c.webkit_website_data_manager_set_favicons_enabled(c.webkit_network_session_get_website_data_manager(session), 1);
    c.connect(session, "download-started", &onDownload, null);
}

fn onCommandLine(_: c.Ptr, cmd: c.Ptr, _: c.Opt) callconv(.c) c_int {
    var n: c_int = 0;
    const argv = c.g_application_command_line_get_arguments(cmd, &n);
    defer c.g_strfreev(@ptrCast(argv));
    const args = argv[0..@intCast(n)];
    var private = false;
    var new_window = false;
    for (args[@min(1, args.len)..]) |x| {
        if (std.mem.eql(u8, std.mem.span(x.?), "--private")) private = true;
        if (std.mem.eql(u8, std.mem.span(x.?), "--new-window")) new_window = true;
    }
    var win: ?*Window = null;
    if (!private and !new_window) {
        for (app.windows.items) |w| if (!w.private) {
            win = w;
        };
    }
    var opened = false;
    if (win == null) {
        const first = app.windows.items.len == 0;
        win = Window.open(private);
        if (first and !private) opened = restoreSession(win.?);
    }
    for (args[@min(1, args.len)..]) |x| {
        const s = std.mem.span(x.?);
        if (std.mem.startsWith(u8, s, "--")) continue;
        const file = c.g_application_command_line_create_file_for_arg(cmd, x.?);
        defer c.g_object_unref(file);
        const path = c.g_file_get_path(file);
        defer c.g_free(path);
        if (path != null and c.g_file_test(path.?, 1 << 4) != 0) {
            const uri = c.g_file_get_uri(file);
            defer c.g_free(uri);
            _ = win.?.addTab(uri, true);
        } else {
            const uri = toUri(s);
            defer a.free(uri);
            _ = win.?.addTab(uri, true);
        }
        opened = true;
    }
    if (!opened and c.gtk_notebook_get_n_pages(win.?.book) == 0) {
        _ = win.?.addTab(address.home, true);
        win.?.askAddress();
    }
    c.gtk_window_present(win.?.gtk);
    return 0;
}

/// 入力された文字列を、開くべき URL にする。
fn toUri(input: []const u8) [:0]u8 {
    const s = address.trim(input);
    return switch (address.classify(s)) {
        .url => join(&.{s}),
        .https_host => join(&.{ "https://", s }),
        .http_host => join(&.{ "http://", s }),
        .path => blk: {
            const z = join(&.{s});
            defer a.free(z);
            const uri = c.g_filename_to_uri(z, null, null) orelse break :blk searchUri(s);
            defer c.g_free(uri);
            break :blk join(&.{std.mem.span(uri)});
        },
        .search => searchUri(if (s.len > 0 and s[0] == '?') s[1..] else s),
    };
}

fn searchUri(words: []const u8) [:0]u8 {
    const z = join(&.{words});
    defer a.free(z);
    const q = c.g_uri_escape_string(z, null, 0);
    defer c.g_free(q);
    return join(&.{ address.search, std.mem.span(q) });
}

// ---------------------------------------------------------------------------
// 保存ファイル

pub fn readFile(dir: []const u8, name: []const u8) ?[]u8 {
    const path = join(&.{ dir, name });
    defer a.free(path);
    var p: ?[*]u8 = null;
    var n: usize = 0;
    if (c.g_file_get_contents(path, &p, &n, null) == 0) return null;
    return p.?[0..n];
}

pub fn writeFile(dir: []const u8, name: []const u8, data: []const u8) void {
    const path = join(&.{ dir, name });
    defer a.free(path);
    // 一時ファイルに書いて差し替えるので、途中で落ちても前の内容が残る
    _ = c.g_file_set_contents_full(path, data.ptr, @intCast(data.len), 1, 0o600, null);
}

pub fn readInto(s: *store.Store, name: []const u8) void {
    const data = readFile(app.data_dir, name) orelse return;
    defer c.g_free(data.ptr);
    s.parse(data) catch oom();
}

pub fn saveStore(s: *store.Store, name: []const u8, keep: usize) void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const items = s.list.items;
    for (items[items.len -| keep..]) |e| s.formatLine(&out, e) catch oom();
    writeFile(app.data_dir, name, out.items);
}

const history_file = "/history.tsv";
const max_history = 20_000;

fn loadHistory() void {
    readInto(&app.history, history_file);
    if (app.history.lines <= max_history * 2) return;
    // 追記だけでは増え続けるので、新しい順に max_history 件へ詰める
    std.mem.sort(store.Entry, app.history.list.items, {}, struct {
        fn older(_: void, x: store.Entry, y: store.Entry) bool {
            return x.time < y.time;
        }
    }.older);
    saveStore(&app.history, history_file, max_history);
    app.history.clear();
    readInto(&app.history, history_file);
}

fn recordVisit(url: []const u8, title: []const u8, time: i64) void {
    app.history.put(url, title, time) catch oom();
    const i = app.history.by_url.get(url) orelse return;
    appendLine(&app.history, app.history.list.items[i], history_file);
    sync.visited(url, title, time);
}

/// ほかの端末の履歴を取り込む。手元の方が新しいものは変えない。
pub fn addHistory(list: []const sync.Page) void {
    var changed = false;
    for (list) |p| {
        if (app.history.by_url.get(p.url)) |i| if (app.history.list.items[i].time >= p.time) continue;
        app.history.put(p.url, p.title, p.time) catch oom();
        changed = true;
    }
    if (changed) saveStore(&app.history, history_file, max_history);
}

pub fn appendLine(s: *store.Store, e: store.Entry, name: []const u8) void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(a);
    s.formatLine(&line, e) catch oom();
    const path = join(&.{ app.data_dir, name });
    defer a.free(path);
    const fd = open(path, 0o1 | 0o100 | 0o2000 | 0o2000000, @as(c_uint, 0o600)); // WRONLY|CREAT|APPEND|CLOEXEC
    if (fd < 0) return;
    _ = write(fd, line.items.ptr, line.items.len);
    _ = close(fd);
}
extern fn open(path: c.Str, flags: c_int, ...) c_int;
extern fn close(fd: c_int) c_int;

fn saveSession() void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    for (app.windows.items) |w| {
        if (w.private) continue;
        for (0..@intCast(c.gtk_notebook_get_n_pages(w.book))) |i| {
            const view = c.gtk_notebook_get_nth_page(w.book, @intCast(i)) orelse continue;
            const uri = std.mem.span(uriOf(view) orelse continue);
            out.appendSlice(a, uri) catch oom();
            out.append(a, '\n') catch oom();
        }
    }
    writeFile(app.data_dir, "/session", out.items);
}

fn restoreSession(w: *Window) bool {
    const data = readFile(app.data_dir, "/session") orelse return false;
    defer c.g_free(data.ptr);
    var uris: std.ArrayList([:0]u8) = .empty;
    defer {
        for (uris.items) |u| a.free(u);
        uris.deinit(a);
    }
    var it = std.mem.tokenizeScalar(u8, data, '\n');
    while (it.next()) |uri| {
        if (uris.items.len == 60) break;
        // 以前の版の検索画面は、もう開けない
        uris.append(a, join(&.{if (std.mem.startsWith(u8, uri, "saguri:")) address.home else uri})) catch oom();
    }
    if (uris.items.len == 0) return false;
    // 読み込むのは最後のタブだけ。残りは開いたときに読み込むので、起動が軽い
    const last = uris.items.len - 1;
    _ = w.addTab(uris.items[last], true);
    for (uris.items[0..last], 0..) |uri, i| w.addSleeping(uri, @intCast(i));
    return true;
}

// ---------------------------------------------------------------------------
// 広告ブロック

fn loadFilters() void {
    var texts: std.ArrayList([]const u8) = .empty;
    defer texts.deinit(a);
    texts.append(a, @embedFile("blocklist.txt")) catch oom();
    const dir = join(&.{ app.config_dir, "/filters" });
    defer a.free(dir);
    if (c.g_dir_open(dir, 0, null)) |d| {
        defer c.g_dir_close(d);
        while (c.g_dir_read_name(d)) |name| {
            const n = std.mem.span(name);
            if (!std.mem.endsWith(u8, n, ".txt")) continue;
            const slash = join(&.{ "/", n });
            defer a.free(slash);
            if (readFile(dir, slash)) |t| texts.append(a, t) catch oom();
        }
    }
    defer for (texts.items[1..]) |t| c.g_free(@constCast(t.ptr));

    const res = filter.convert(a, texts.items) catch oom();
    defer a.free(res.json);
    const path = join(&.{ app.cache_dir, "/filters" });
    defer a.free(path);
    const fs = c.webkit_user_content_filter_store_new(path);
    // 内容のハッシュを名前にして、前回変換したものがあれば使い回す
    const load = a.create(FilterLoad) catch oom();
    var id: [24]u8 = undefined;
    const name = std.fmt.bufPrint(&id, "f{x}", .{std.hash.Wyhash.hash(0, res.json)}) catch unreachable;
    load.* = .{ .id = join(&.{name}), .json = c.g_bytes_new(res.json.ptr, res.json.len) };
    c.webkit_user_content_filter_store_load(fs, load.id, null, onFilterLoaded, load);
}

const FilterLoad = struct { id: [:0]u8, json: c.Ptr };

fn onFilterLoaded(fs: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    const load: *FilterLoad = @ptrCast(@alignCast(data.?));
    if (c.webkit_user_content_filter_store_load_finish(fs.?, r, null)) |f| {
        useFilter(f);
        finishFilter(fs.?, load);
    } else {
        c.webkit_user_content_filter_store_save(fs.?, load.id, load.json, null, onFilterSaved, load);
    }
}

fn onFilterSaved(fs: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    var e: ?*c.GError = null;
    if (c.webkit_user_content_filter_store_save_finish(fs.?, r, &e)) |f| {
        useFilter(f);
    } else {
        const msg = std.mem.span(e.?.message);
        std.debug.print("kagari: 広告ブロック一覧を読み込めません: {s}\n", .{msg});
        for (app.windows.items) |w| w.say("広告ブロック一覧を読み込めませんでした。~/.config/kagari/filters を確かめてください。");
        c.g_error_free(e.?);
    }
    finishFilter(fs.?, @ptrCast(@alignCast(data.?)));
}

fn finishFilter(fs: c.Ptr, load: *FilterLoad) void {
    c.g_bytes_unref(load.json);
    a.free(load.id);
    a.destroy(load);
    c.g_object_unref(fs);
}

/// 公開されている一覧を取り込む。標準の一覧より広く防げるが、読み込みは少し重くなる。
const Lists = struct {
    window: *Window,
    ok: bool = true,
    const from = [_][2][:0]const u8{
        .{ "/filters/kagari-easylist.txt", "https://easylist.to/easylist/easylist.txt" },
        .{ "/filters/kagari-japanese.txt", "https://filters.adtidy.org/extension/ublock/filters/7.txt" },
    };
};
var lists_busy = false;

fn updateLists(w: *Window) void {
    if (lists_busy) return;
    lists_busy = true;
    w.sayFor("広告ブロック一覧を取得しています…", 0);
    const x = a.create(Lists) catch oom();
    x.* = .{ .window = w };
    c.g_thread_unref(c.g_thread_new("kagari-lists", fetchLists, x));
}

fn fetchLists(data: c.Opt) callconv(.c) c.Opt {
    const x: *Lists = @ptrCast(@alignCast(data.?));
    const soup = c.soup_session_new_with_options("timeout", @as(c_uint, 30), @as(?*anyopaque, null));
    defer c.g_object_unref(soup);
    const dir = join(&.{ app.config_dir, "/filters" });
    defer a.free(dir);
    _ = c.g_mkdir_with_parents(dir, 0o700);
    for (Lists.from) |l| {
        const msg = c.soup_message_new("GET", l[1]).?;
        defer c.g_object_unref(msg);
        const bytes = c.soup_session_send_and_read(soup, msg, null, null);
        defer if (bytes) |b| c.g_bytes_unref(b);
        var n: usize = 0;
        const p = if (bytes) |b| c.g_bytes_get_data(b, &n) else null;
        // 途中のエラー画面などを一覧として保存しない
        if (p != null and c.soup_message_get_status(msg) == 200 and std.mem.indexOf(u8, p.?[0..@min(n, 200)], "[Adblock Plus") != null) {
            writeFile(app.config_dir, l[0], p.?[0..n]);
        } else x.ok = false;
    }
    _ = c.g_idle_add(onLists, x);
    return null;
}

fn onLists(data: c.Opt) callconv(.c) c_int {
    const x: *Lists = @ptrCast(@alignCast(data.?));
    defer a.destroy(x);
    lists_busy = false;
    loadFilters();
    if (Window.alive(x.window)) |w| w.say(if (x.ok) "広告ブロック一覧を更新しました。準備ができしだい、次に開くページから効きます。" else "広告ブロック一覧の一部を取得できませんでした。接続を確かめて、もう一度試してください。");
    return 0;
}

/// 開いているすべてのタブに、広告ブロックの入り切りを反映する。
fn applyFilter() void {
    for (app.windows.items) |w| {
        for (0..@intCast(c.gtk_notebook_get_n_pages(w.book))) |i| {
            const m = c.webkit_web_view_get_user_content_manager(c.gtk_notebook_get_nth_page(w.book, @intCast(i)) orelse continue);
            c.webkit_user_content_manager_remove_all_filters(m);
            if (app.block_ads) if (app.filter) |f| c.webkit_user_content_manager_add_filter(m, f);
        }
    }
}

fn useFilter(f: c.Ptr) void {
    app.filter = f;
    if (app.block_ads) applyFilter();
}

// ---------------------------------------------------------------------------
// kagari:// の画面

fn onKagariScheme(req: c.Ptr, _: c.Opt) callconv(.c) void {
    const uri = std.mem.span(c.webkit_uri_scheme_request_get_uri(req));
    if (std.mem.eql(u8, uri, address.home)) return finishHtml(req, pages.home);
    const d = c.g_date_time_new_now_local();
    const offset = @divTrunc(c.g_date_time_get_utc_offset(d), 1_000_000);
    c.g_date_time_unref(d);

    if (std.mem.eql(u8, uri, "kagari://app/tabs")) {
        const html = pages.devices(a, sync.devices(), sync.signedIn()) catch oom();
        defer a.free(html);
        return finishHtml(req, html);
    }

    var query: [:0]u8 = join(&.{""});
    defer a.free(query);
    if (std.mem.indexOf(u8, uri, "?q=")) |i| {
        const raw = join(&.{uri[i + 3 ..]});
        defer a.free(raw);
        std.mem.replaceScalar(u8, raw, '+', ' ');
        if (c.g_uri_unescape_string(raw, null)) |q| {
            defer c.g_free(q);
            a.free(query);
            query = join(&.{std.mem.span(q)});
        }
    }
    const what: pages.List, const from = if (std.mem.startsWith(u8, uri, "kagari://app/bookmarks"))
        .{ pages.List{ .title = "ブックマーク", .action = "/bookmarks", .empty = "ブックマークはまだありません。Ctrl+D か、アドレス欄の右の星で追加できます。", .by_day = false }, &app.bookmarks }
    else
        .{ pages.List{ .title = "履歴", .action = "/history", .empty = "履歴はありません。", .by_day = true }, &app.history };
    const html = pages.list(a, from, what, query, offset) catch oom();
    defer a.free(html);
    finishHtml(req, html);
}

fn finishHtml(req: c.Ptr, html: []const u8) void {
    const bytes = c.g_bytes_new(html.ptr, html.len);
    defer c.g_bytes_unref(bytes);
    const stream = c.g_memory_input_stream_new_from_bytes(bytes);
    defer c.g_object_unref(stream);
    c.webkit_uri_scheme_request_finish(req, stream, @intCast(html.len), "text/html");
}

// ---------------------------------------------------------------------------
// ウィンドウ

const max_choices = 8;

pub const Window = struct {
    gtk: c.Ptr,
    private: bool,
    session: c.Ptr,
    book: c.Ptr, // タブ。各ページは WebKitWebView そのもの
    panel: c.Ptr, // アドレス欄。使うときと新しいタブでだけ、ページの上に浮かべる
    entry: c.Ptr,
    address: c.Ptr,
    back: c.Ptr,
    forward: c.Ptr,
    reload: c.Ptr,
    star: c.Ptr,
    extensions: c.Ptr,
    popover: c.Ptr,
    choices: c.Ptr,
    choice_uris: [max_choices]?[:0]u8 = @splat(null),
    choice_tabs: [max_choices]bool = undefined, // 開いているタブを指す候補
    find_bar: c.Ptr,
    find_entry: c.Ptr,
    status: c.Ptr,
    status_text: c.Ptr,
    status_open: c.Ptr,
    status_path: ?[:0]u8 = null,
    status_timer: c_uint = 0,
    setting_text: bool = false, // プログラムから入力欄を書き換えている間だけ true
    editing: bool = false, // 利用者が入力欄を編集中
    closing: bool = false,

    pub fn open(private: bool) *Window {
        const w = a.create(Window) catch oom();
        const gtk = c.gtk_application_window_new(app.gtk);
        const top = c.gtk_box_new(1, 2);
        const bottom = c.gtk_box_new(1, 2);
        const overlay = c.gtk_overlay_new();
        const status = c.gtk_box_new(0, 8);
        w.* = .{
            .gtk = gtk,
            .private = private,
            .session = if (private) c.webkit_network_session_new_ephemeral() else c.g_object_ref(app.session),
            .book = c.gtk_notebook_new(),
            .panel = c.gtk_box_new(0, 4),
            .entry = c.gtk_entry_new(),
            .address = actionButton("system-search-symbolic", "検索かアドレス", "win.address"),
            .back = actionButton("go-previous-symbolic", "戻る", "win.back"),
            .forward = actionButton("go-next-symbolic", "進む", "win.forward"),
            .reload = actionButton("view-refresh-symbolic", "再読み込み", "win.reload"),
            .star = actionButton("non-starred-symbolic", "ブックマークに追加", "win.bookmark"),
            .extensions = actionButton(ext.symbol(gtk), "拡張機能", "win.extensions"),
            .popover = c.gtk_popover_new(),
            .choices = c.gtk_list_box_new(),
            .find_bar = c.gtk_search_bar_new(),
            .find_entry = c.gtk_search_entry_new(),
            .status = status,
            .status_text = c.gtk_label_new(null),
            .status_open = c.gtk_button_new_with_label("フォルダを開く"),
        };
        if (private) prepareSession(w.session);
        c.gtk_window_set_default_size(gtk, 1180, 800);
        installActions(w);

        // 左の縦バーはアイコンだけ。上から、操作、タブ、新しいタブとメニュー
        const menu = c.gtk_menu_button_new();
        c.gtk_menu_button_set_icon_name(menu, "open-menu-symbolic");
        c.gtk_menu_button_set_menu_model(menu, buildMenu());
        c.gtk_menu_button_set_primary(menu, 1);
        c.gtk_menu_button_set_direction(menu, 3);
        c.gtk_widget_set_tooltip_text(menu, "メニュー");
        for ([_]c.Ptr{ w.address, w.back, w.forward, w.reload }) |b| c.gtk_box_append(top, b);
        for ([_]c.Ptr{ actionButton("tab-new-symbolic", "新しいタブ", "win.new-tab"), w.extensions, menu }) |b| c.gtk_box_append(bottom, b);
        const handle = c.gtk_window_handle_new(); // 余白をつかんでウィンドウを動かせる
        c.gtk_window_handle_set_child(handle, top);
        c.gtk_widget_add_css_class(top, "bar");
        c.gtk_widget_add_css_class(bottom, "bar");
        // 見えない部品を渡すと、GTK は標準のタイトルバーを付けない
        const nothing = c.gtk_box_new(0, 0);
        c.gtk_widget_set_visible(nothing, 0);
        c.gtk_window_set_titlebar(gtk, nothing);
        c.gtk_widget_add_css_class(gtk, "glass");
        if (private) c.gtk_widget_add_css_class(gtk, "private");

        c.gtk_widget_add_css_class(w.panel, "address");
        c.gtk_widget_set_halign(w.panel, 3);
        c.gtk_widget_set_focus_on_click(w.star, 0);
        c.gtk_box_append(w.panel, w.entry);
        c.gtk_box_append(w.panel, w.star);
        c.gtk_widget_set_hexpand(w.entry, 1);
        c.gtk_editable_set_width_chars(w.entry, 12); // 狭いウィンドウではここまで縮む
        c.gtk_editable_set_max_width_chars(w.entry, 56);
        c.gtk_entry_set_input_purpose(w.entry, 5); // URL
        c.gtk_entry_set_placeholder_text(w.entry, if (private) "検索語かアドレス（プライベート）" else "検索語かアドレス");
        c.gtk_entry_set_icon_activatable(w.entry, 0, 0);
        c.connect(w.entry, "activate", &onEntryActivate, w);
        c.connect(w.entry, "changed", &onEntryChanged, w);
        // 上下・Esc は IME が使わなかったときだけ届くよう、子の GtkText より後 (バブル段階) で受ける
        const keys = c.gtk_event_controller_key_new();
        c.connect(keys, "key-pressed", &onEntryKey, w);
        c.gtk_widget_add_controller(w.entry, keys);
        const focus = c.gtk_event_controller_focus_new();
        c.connect(focus, "enter", &onEntryFocus, w);
        c.connect(focus, "leave", &onEntryBlur, w);
        c.gtk_widget_add_controller(w.entry, focus);

        // 入力候補
        c.gtk_widget_set_parent(w.popover, w.entry);
        c.gtk_popover_set_autohide(w.popover, 0);
        c.gtk_popover_set_has_arrow(w.popover, 0);
        c.gtk_popover_set_position(w.popover, 3);
        c.gtk_widget_set_can_focus(w.popover, 0);
        c.gtk_popover_set_child(w.popover, w.choices);
        c.connect(w.choices, "row-activated", &onChoice, w);

        // ページ内検索
        const find_box = c.gtk_box_new(0, 4);
        c.gtk_box_append(find_box, w.find_entry);
        c.gtk_box_append(find_box, actionButton("go-up-symbolic", "前の一致", "win.find-previous"));
        c.gtk_box_append(find_box, actionButton("go-down-symbolic", "次の一致", "win.find-next"));
        c.gtk_search_bar_set_child(w.find_bar, find_box);
        c.gtk_search_bar_connect_entry(w.find_bar, w.find_entry);
        c.gtk_search_bar_set_show_close_button(w.find_bar, 1);
        c.connect(w.find_entry, "search-changed", &onFindChanged, w);
        c.connect(w.find_entry, "activate", &onFindNext, w);
        c.connect(w.find_entry, "next-match", &onFindNext, w);
        c.connect(w.find_entry, "previous-match", &onFindPrevious, w);
        c.connect(w.find_bar, "notify::search-mode-enabled", &onFindToggled, w);

        // タブ
        c.gtk_notebook_set_tab_pos(w.book, 0);
        c.gtk_notebook_set_scrollable(w.book, 1);
        c.gtk_notebook_set_action_widget(w.book, handle, 0);
        c.gtk_notebook_set_show_border(w.book, 0);
        c.gtk_widget_set_vexpand(w.book, 1);
        c.gtk_notebook_set_action_widget(w.book, bottom, 1);
        c.connect(w.book, "switch-page", &onSwitchPage, w);

        // 下部の通知
        c.gtk_widget_add_css_class(status, "status");
        c.gtk_label_set_ellipsize(w.status_text, 2);
        c.gtk_label_set_xalign(w.status_text, 0);
        c.gtk_widget_set_hexpand(w.status_text, 1);
        c.gtk_box_append(status, w.status_text);
        c.gtk_box_append(status, w.status_open);
        c.connect(w.status_open, "clicked", &onStatusOpen, w);
        const hide = c.gtk_button_new_from_icon_name("window-close-symbolic");
        c.gtk_button_set_has_frame(hide, 0);
        c.gtk_widget_set_tooltip_text(hide, "通知を閉じる");
        c.connect(hide, "clicked", &onStatusClose, w);
        c.gtk_box_append(status, hide);
        c.gtk_widget_set_visible(status, 0);

        // 検索欄と通知はページの上に浮かべ、下のページをぼかして透かす
        c.gtk_widget_add_css_class(w.find_bar, "find");
        c.gtk_widget_set_halign(w.find_bar, 2);
        c.gtk_widget_set_valign(w.find_bar, 1);
        c.gtk_widget_set_valign(status, 2);
        c.gtk_widget_set_halign(status, 2); // 縦バーに重ねない
        c.gtk_overlay_set_child(overlay, w.book);
        c.gtk_overlay_add_overlay(overlay, w.panel);
        c.gtk_overlay_add_overlay(overlay, w.find_bar);
        c.gtk_overlay_add_overlay(overlay, status);
        c.gtk_window_set_child(gtk, overlay);
        c.connect(gtk, "close-request", &onCloseRequest, w);
        installCss(gtk);
        app.windows.append(a, w) catch oom();
        return w;
    }

    fn from(data: c.Opt) *Window {
        return @ptrCast(@alignCast(data.?));
    }

    /// 非同期処理から戻ったときに、ウィンドウがまだあるかを確かめる。
    pub fn alive(data: c.Opt) ?*Window {
        for (app.windows.items) |w| if (@as(?*anyopaque, w) == data) return w;
        return null;
    }

    pub fn view(w: *Window) ?c.Ptr {
        const i = c.gtk_notebook_get_current_page(w.book);
        return if (i < 0) null else c.gtk_notebook_get_nth_page(w.book, i);
    }

    pub fn addTab(w: *Window, uri: c.Str, front: bool) c.Ptr {
        const v = w.newView(ext.content(w.private));
        w.attach(v, front, null);
        c.webkit_web_view_load_uri(v, uri);
        return v;
    }

    /// 開かれるまで読み込まないタブ。題名とアイコンは前回の記録から出す。
    fn addSleeping(w: *Window, uri: c.Str, at: c_int) void {
        const v = w.newView(ext.content(w.private));
        c.g_object_set_data_full(v, "sleeping", c.g_strdup(uri), c.g_free);
        w.attach(v, false, at);
        const title = join(&.{titleOf(v)});
        defer a.free(title);
        nameTab(v, title);
        const db = c.webkit_website_data_manager_get_favicon_database(c.webkit_network_session_get_website_data_manager(w.session)) orelse return;
        c.webkit_favicon_database_get_favicon(db, uri, null, &onStoredIcon, c.g_object_ref(v));
    }

    pub fn newView(w: *Window, content: c.Ptr) c.Ptr {
        return c.g_object_new(
            c.webkit_web_view_get_type(),
            "network-session",
            w.session,
            "settings",
            app.settings,
            "user-content-manager",
            content,
            @as(?*anyopaque, null),
        );
    }

    /// at が null なら、表示中のタブの次に入れる。
    pub fn attach(w: *Window, v: c.Ptr, front: bool, at: ?c_int) void {
        const icon = c.gtk_image_new();
        const close_btn = c.gtk_button_new_from_icon_name("window-close-symbolic");
        const tab = c.gtk_overlay_new();
        c.gtk_image_set_from_icon_name(icon, "text-html-symbolic");
        c.gtk_widget_set_size_request(icon, 34, 34);
        c.gtk_button_set_has_frame(close_btn, 0);
        c.gtk_widget_add_css_class(close_btn, "tab-close");
        c.gtk_widget_set_focus_on_click(close_btn, 0);
        c.gtk_widget_set_tooltip_text(close_btn, "タブを閉じる");
        c.gtk_widget_set_halign(close_btn, 2);
        c.gtk_widget_set_valign(close_btn, 1);
        c.gtk_overlay_set_child(tab, icon);
        const sound = c.gtk_image_new();
        c.gtk_widget_add_css_class(sound, "tab-sound");
        c.gtk_widget_set_halign(sound, 2);
        c.gtk_widget_set_valign(sound, 2);
        c.gtk_widget_set_visible(sound, 0);
        c.gtk_overlay_add_overlay(tab, sound);
        c.gtk_overlay_add_overlay(tab, close_btn);
        c.g_object_set_data(v, "sound", sound);
        c.g_object_set_data(v, "window", w);
        c.g_object_set_data(v, "icon", icon);
        c.g_object_set_data(v, "tab", tab);
        nameTab(v, "新しいタブ");
        c.connect(close_btn, "clicked", &onTabClose, v);
        const middle = c.gtk_gesture_click_new();
        c.gtk_gesture_single_set_button(middle, 2);
        c.connect(middle, "released", &onTabMiddle, v);
        c.gtk_widget_add_controller(tab, middle);

        if (!w.private) ext.bind(v);
        c.connect(v, "context-menu", &ext.onContextMenu, null);
        c.connect(v, "load-changed", &onLoadChanged, null);
        c.connect(v, "load-failed", &onLoadFailed, null);
        c.connect(v, "load-failed-with-tls-errors", &onTlsFailed, null);
        c.connect(v, "web-process-terminated", &onCrashed, null);
        c.connect(v, "notify::title", &onTitle, null);
        c.connect(v, "notify::uri", &onUri, null);
        c.connect(v, "notify::favicon", &onFavicon, null);
        c.connect(v, "notify::is-loading", &onProgress, null);
        c.connect(v, "notify::estimated-load-progress", &onProgress, null);
        c.connect(v, "notify::is-playing-audio", &onSound, null);
        c.connect(v, "notify::is-muted", &onSound, null);
        c.connect(v, "decide-policy", &onPolicy, null);
        c.connect(v, "permission-request", &onPermission, null);
        c.connect(v, "create", &onCreate, null);
        c.connect(v, "close", &onViewClose, null);
        c.connect(v, "enter-fullscreen", &onEnterFullscreen, null);
        c.connect(v, "leave-fullscreen", &onLeaveFullscreen, null);

        seeThrough(v, true);
        const i = c.gtk_notebook_insert_page(w.book, v, tab, at orelse c.gtk_notebook_get_current_page(w.book) + 1);
        c.gtk_notebook_set_tab_reorderable(w.book, v, 1);
        ext.created(w, v);
        if (front) {
            c.gtk_notebook_set_current_page(w.book, i);
            _ = c.gtk_widget_grab_focus(v);
            w.show(v);
        }
    }

    pub fn closeTab(w: *Window, v: c.Ptr) void {
        const i = c.gtk_notebook_page_num(w.book, v);
        if (i < 0) return;
        if (!w.private) if (uriOf(v)) |uri| {
            app.closed.append(a, join(&.{std.mem.span(uri)})) catch oom();
            if (app.closed.items.len > 30) a.free(app.closed.orderedRemove(0));
        };
        if (c.gtk_notebook_get_n_pages(w.book) == 1) return c.gtk_window_close(w.gtk);
        ext.removed(w, v);
        c.g_object_set_data(v, "window", null);
        c.gtk_notebook_remove_page(w.book, i);
        saveSession();
    }

    fn setText(w: *Window, s: c.Str) void {
        w.setting_text = true;
        c.gtk_editable_set_text(w.entry, s);
        w.setting_text = false;
        w.editing = false;
    }

    /// アドレス欄を出して、すぐ打てるようにする。
    fn askAddress(w: *Window) void {
        c.gtk_widget_set_visible(w.panel, 1);
        _ = c.gtk_widget_grab_focus(w.entry);
        if (!w.editing) c.gtk_editable_select_region(w.entry, 0, -1);
    }

    /// 使い終わったアドレス欄を隠す。新しいタブでは中央に出したままにする。
    fn settle(w: *Window) void {
        const uri: []const u8 = if (w.view()) |v| std.mem.span(uriOf(v) orelse "") else "";
        const home = std.mem.eql(u8, uri, address.home);
        const typing = if (c.gtk_window_get_focus(w.gtk)) |f| c.gtk_widget_is_ancestor(f, w.panel) != 0 else false;
        c.gtk_widget_set_valign(w.panel, if (home) 3 else 1);
        c.gtk_widget_set_visible(w.panel, @intFromBool(home or typing));
        c.gtk_widget_set_visible(w.star, @intFromBool(!home));
    }

    /// 表示中のタブに合わせて、縦バーとアドレス欄を更新する。
    fn show(w: *Window, v: c.Ptr) void {
        const uri: []const u8 = if (c.webkit_web_view_get_uri(v)) |u| std.mem.span(u) else "";
        if (!w.editing) w.showAddress(uri);
        w.settle();
        // アドレスはふだん見えないので、縦バーのボタンで知らせる
        const plain = std.mem.startsWith(u8, uri, "http://");
        c.gtk_button_set_icon_name(w.address, if (plain) "channel-insecure-symbolic" else "system-search-symbolic");
        const tip = join(&.{ if (plain) "暗号化されていない接続: " else "", if (uri.len == 0 or std.mem.eql(u8, uri, address.home)) "検索かアドレス" else uri });
        defer a.free(tip);
        c.gtk_widget_set_tooltip_text(w.address, tip);
        c.gtk_widget_set_sensitive(w.back, c.webkit_web_view_can_go_back(v));
        c.gtk_widget_set_sensitive(w.forward, c.webkit_web_view_can_go_forward(v));

        const loading = c.webkit_web_view_is_loading(v) != 0;
        c.gtk_button_set_icon_name(w.reload, if (loading) "process-stop-symbolic" else "view-refresh-symbolic");
        c.gtk_widget_set_tooltip_text(w.reload, if (loading) "読み込みを中止" else "再読み込み");
        c.gtk_entry_set_progress_fraction(w.entry, if (loading) c.webkit_web_view_get_estimated_load_progress(v) else 0);

        const marked = app.bookmarks.has(uri);
        c.gtk_button_set_icon_name(w.star, if (marked) "starred-symbolic" else "non-starred-symbolic");
        c.gtk_widget_set_tooltip_text(w.star, if (marked) "ブックマークから外す" else "ブックマークに追加");
        c.gtk_widget_set_sensitive(w.star, @intFromBool(address.isWeb(uri)));

        const title: []const u8 = if (c.webkit_web_view_get_title(v)) |t| std.mem.span(t) else "";
        const full = join(&.{ if (title.len > 0) title else "kagari", if (w.private) "（プライベート）" else "" });
        defer a.free(full);
        c.gtk_window_set_title(w.gtk, full);
    }

    fn showAddress(w: *Window, uri: []const u8) void {
        const secure = std.mem.startsWith(u8, uri, "https://");
        const plain = std.mem.startsWith(u8, uri, "http://");
        c.gtk_entry_set_icon_from_icon_name(w.entry, 0, if (secure) "channel-secure-symbolic" else if (plain) "channel-insecure-symbolic" else "system-search-symbolic");
        c.gtk_entry_set_icon_tooltip_text(w.entry, 0, if (secure) "暗号化された接続" else if (plain) "暗号化されていない接続" else null);

        if (std.mem.eql(u8, uri, address.home)) return w.setText("");
        const search = address.search;
        if (std.mem.startsWith(u8, uri, search)) {
            // 検索結果では URL の代わりに検索語を出し、そのまま直せるようにする
            const rest = uri[search.len..];
            const raw = join(&.{rest[0 .. std.mem.indexOfScalar(u8, rest, '&') orelse rest.len]});
            defer a.free(raw);
            std.mem.replaceScalar(u8, raw, '+', ' ');
            if (c.g_uri_unescape_string(raw, null)) |q| {
                defer c.g_free(q);
                return w.setText(q);
            }
        }
        const z = join(&.{uri});
        defer a.free(z);
        if (c.webkit_uri_for_display(z)) |d| {
            defer c.g_free(d);
            return w.setText(d);
        }
        w.setText(z);
    }

    fn navigate(w: *Window, uri: c.Str) void {
        w.editing = false;
        c.gtk_popover_popdown(w.popover);
        const v = w.view() orelse return;
        c.webkit_web_view_load_uri(v, uri);
        _ = c.gtk_widget_grab_focus(v);
    }

    pub fn say(w: *Window, message: []const u8) void {
        w.sayFor(message, 8000);
    }

    /// ms が 0 なら、次の通知か利用者が閉じるまで出し続ける。
    pub fn sayFor(w: *Window, message: []const u8, ms: c_uint) void {
        const valid = c.g_utf8_make_valid(message.ptr, @intCast(message.len));
        defer c.g_free(valid);
        if (w.status_timer != 0) _ = c.g_source_remove(w.status_timer);
        w.status_timer = if (ms > 0) c.g_timeout_add(ms, onStatusTimer, w) else 0;
        c.gtk_label_set_text(w.status_text, valid);
        c.gtk_widget_set_visible(w.status_open, 0);
        c.gtk_widget_set_visible(w.status, 1);
    }

    fn hideStatus(w: *Window) void {
        if (w.status_timer != 0) _ = c.g_source_remove(w.status_timer);
        w.status_timer = 0;
        c.gtk_widget_set_visible(w.status, 0);
    }

    fn hideChoices(w: *Window) void {
        c.gtk_popover_popdown(w.popover);
        c.gtk_list_box_unselect_all(w.choices);
    }

    fn showChoices(w: *Window) void {
        while (c.gtk_list_box_get_row_at_index(w.choices, 0)) |row| c.gtk_list_box_remove(w.choices, row);
        for (&w.choice_uris) |*u| {
            if (u.*) |x| a.free(x);
            u.* = null;
        }
        const input = address.trim(std.mem.span(c.gtk_editable_get_text(w.entry)));
        var found: [max_choices]store.Match = undefined;
        const hits = app.history.match(input, now(), &found);
        var marked: [max_choices]store.Match = undefined;
        const marks = app.bookmarks.match(input, now(), &marked);
        var tabs: store.Store = .init(a);
        defer tabs.deinit();
        for (0..@intCast(c.gtk_notebook_get_n_pages(w.book))) |i| {
            const v = c.gtk_notebook_get_nth_page(w.book, @intCast(i)).?;
            if (w.view() == v) continue;
            tabs.put(std.mem.span(uriOf(v) orelse continue), titleOf(v), 0) catch oom();
        }
        var opened: [3]store.Match = undefined;
        const here = tabs.match(input, now(), &opened);
        var n: usize = 0;
        for ([_][]store.Match{ here, marks[0..@min(3, marks.len)], hits }, 0..) |group, kind| {
            next: for (group) |m| {
                if (n == max_choices) break;
                for (w.choice_uris[0..n]) |u| if (std.mem.eql(u8, u.?, m.entry.url)) continue :next;
                w.choice_uris[n] = join(&.{m.entry.url});
                w.choice_tabs[n] = kind == 0;
                c.gtk_list_box_append(w.choices, choiceRow(m.entry, kind == 0));
                n += 1;
            }
        }
        if (n == 0) return w.hideChoices();
        c.gtk_widget_set_size_request(w.popover, c.gtk_widget_get_width(w.entry), -1);
        c.gtk_popover_popup(w.popover);
        c.gtk_list_box_unselect_all(w.choices);
    }

    fn step(w: *Window, by: c_int) void {
        const v = w.view() orelse return;
        const n = c.gtk_notebook_get_n_pages(w.book);
        c.gtk_notebook_set_current_page(w.book, @mod(c.gtk_notebook_page_num(w.book, v) + by, n));
        _ = c.gtk_widget_grab_focus(w.view().?);
    }
};

fn choiceRow(e: *const store.Entry, tab: bool) c.Ptr {
    const box = c.gtk_box_new(1, 0);
    const title = c.gtk_label_new(e.title);
    const url = c.gtk_label_new(if (tab) "開いているタブへ移る" else e.url);
    for ([_]c.Ptr{ title, url }) |l| {
        c.gtk_label_set_ellipsize(l, 3);
        c.gtk_label_set_xalign(l, 0);
        c.gtk_label_set_max_width_chars(l, 60);
        c.gtk_box_append(box, l);
    }
    c.gtk_widget_add_css_class(url, "dim-label");
    c.gtk_widget_add_css_class(url, "caption");
    return box;
}

fn actionButton(icon: c.Str, tip: c.Str, action: c.Str) c.Ptr {
    const b = c.gtk_button_new_from_icon_name(icon);
    c.gtk_button_set_has_frame(b, 0);
    c.gtk_widget_set_tooltip_text(b, tip);
    c.gtk_actionable_set_action_name(b, action);
    c.gtk_widget_set_focus_on_click(b, 0);
    return b;
}

var css_done = false;

fn installCss(widget: c.Ptr) void {
    if (css_done) return;
    css_done = true;
    const p = c.gtk_css_provider_new();
    c.gtk_css_provider_load_from_string(p,
        \\window.glass { background: alpha(@theme_bg_color, .16); }
        \\.glass notebook, .glass notebook > header, .glass notebook > header > tabs, .glass notebook > stack { background: none; border: none; box-shadow: none; }
        \\.glass notebook > header { padding: 6px; background: alpha(@theme_bg_color, .24); }
        \\.glass .address entry, .glass notebook tab:checked, .glass .find > revealer > box, .glass .status {
        \\  color: @theme_text_color; border: 1px solid alpha(white, .40); border-radius: 18px;
        \\  background: alpha(@theme_base_color, .58);
        \\  box-shadow: inset 0 1px 1px alpha(white, .60), 0 1px 5px alpha(black, .20);
        \\}
        \\.glass .address entry, .glass .find > revealer > box, .glass .status { backdrop-filter: blur(16px) saturate(1.6); }
        \\.glass .address { margin: 10px 16px 10px 64px; }
        \\.glass .address entry { min-height: 42px; padding: 0 16px; border-radius: 22px; }
        \\.glass .address entry:focus-within { border-color: @theme_selected_bg_color; outline: 2px solid alpha(@theme_selected_bg_color, .55); outline-offset: 0; }
        \\.glass .bar button, .glass .address button { border: none; border-radius: 12px; min-width: 34px; min-height: 34px; padding: 0; background: none; box-shadow: none; }
        \\.glass .address button { background: alpha(@theme_base_color, .58); border-radius: 22px; min-width: 42px; }
        \\.glass .bar button:hover, .glass .bar button:checked { background: alpha(@theme_base_color, .40); }
        \\.glass .bar image { -gtk-icon-shadow: 0 0 1px @theme_base_color, 0 0 2px @theme_base_color, 0 0 4px @theme_base_color, 0 0 7px @theme_base_color; }
        \\.glass notebook tab { border: 1px solid transparent; border-radius: 12px; min-width: 0; min-height: 0; margin: 1px 0; padding: 0; background: none; }
        \\.glass notebook tab:checked { background: alpha(@theme_base_color, .46); border-radius: 12px; }
        \\.glass notebook tab:hover:not(:checked) { background: alpha(@theme_base_color, .30); }
        \\.tab-close { opacity: 0; min-width: 15px; min-height: 15px; padding: 0; border-radius: 8px; background: @theme_base_color; -gtk-icon-size: 10px; }
        \\tab:checked:hover .tab-close, .tab-close:focus { opacity: 1; }
        \\.tab-sound { -gtk-icon-size: 11px; padding: 1px; border-radius: 7px; background: @theme_base_color; }
        \\.glass .find > revealer > box, .glass .status { padding: 5px 8px; }
        \\.glass .find { margin: 4px 10px 0; padding: 0; background: none; border: none; box-shadow: none; }
        \\.glass .find > revealer > box { margin: 6px; }
        \\.glass .status { margin: 10px 16px; padding-left: 16px; }
        \\.caption { font-size: smaller; }
        \\window.private notebook > header { background: alpha(#8a4fb0, .38); }
    );
    c.gtk_style_context_add_provider_for_display(c.gtk_widget_get_display(widget), p, 600);
}

fn onCloseRequest(_: c.Ptr, data: c.Opt) callconv(.c) c_int {
    const w = Window.from(data);
    var others = false;
    for (app.windows.items) |x| {
        if (x != w and !x.private) others = true;
    }
    // 最後のウィンドウのタブは次回の起動で開き直すので、閉じる前の状態を残す
    if (!w.private and !others) saveSession();
    for (app.windows.items, 0..) |x, i| if (x == w) {
        _ = app.windows.orderedRemove(i);
        break;
    };
    if (!w.private and others) saveSession();

    w.closing = true;
    w.hideStatus();
    _ = c.g_signal_handlers_disconnect_matched(w.book, 1 << 4, 0, 0, null, null, w);
    _ = c.g_signal_handlers_disconnect_matched(w.find_bar, 1 << 4, 0, 0, null, null, w);
    _ = c.g_signal_handlers_disconnect_matched(w.find_entry, 1 << 4, 0, 0, null, null, w);
    _ = c.g_signal_handlers_disconnect_matched(w.entry, 1 << 4, 0, 0, null, null, w);
    for (0..@intCast(c.gtk_notebook_get_n_pages(w.book))) |i| {
        const v = c.gtk_notebook_get_nth_page(w.book, @intCast(i)).?;
        ext.removed(w, v);
        c.g_object_set_data(v, "window", null);
    }
    ext.windowClosing(w);
    c.gtk_widget_unparent(w.popover);
    c.g_object_unref(w.session);
    // 部品からの通知がすべて終わってから解放する
    _ = c.g_timeout_add(1000, freeWindow, w);
    return 0;
}

fn freeWindow(data: c.Opt) callconv(.c) c_int {
    const w = Window.from(data);
    for (w.choice_uris) |u| if (u) |x| a.free(x);
    if (w.status_path) |p| a.free(p);
    a.destroy(w);
    return 0;
}

// ---------------------------------------------------------------------------
// アドレスバー

fn onEntryActivate(_: c.Ptr, data: c.Opt) callconv(.c) void {
    const w = Window.from(data);
    if (c.gtk_widget_get_visible(w.popover) != 0) {
        if (c.gtk_list_box_get_selected_row(w.choices)) |row| return onChoice(w.choices, row, w);
    }
    const text = std.mem.span(c.gtk_editable_get_text(w.entry));
    if (address.trim(text).len == 0) return;
    const uri = toUri(text);
    defer a.free(uri);
    w.navigate(uri);
}

fn onChoice(_: c.Ptr, row: c.Ptr, data: c.Opt) callconv(.c) void {
    const w = Window.from(data);
    const i: usize = @intCast(c.gtk_list_box_row_get_index(row));
    if (i >= max_choices) return;
    const uri = w.choice_uris[i] orelse return;
    if (w.choice_tabs[i]) for (0..@intCast(c.gtk_notebook_get_n_pages(w.book))) |k| {
        const v = c.gtk_notebook_get_nth_page(w.book, @intCast(k)).?;
        if (w.view() == v or !std.mem.eql(u8, std.mem.span(uriOf(v) orelse continue), uri)) continue;
        c.gtk_notebook_set_current_page(w.book, @intCast(k));
        _ = c.gtk_widget_grab_focus(v);
        return;
    };
    w.navigate(uri);
}

fn onEntryChanged(_: c.Ptr, data: c.Opt) callconv(.c) void {
    const w = Window.from(data);
    if (w.setting_text) return;
    w.editing = true;
    w.showChoices();
}

fn onEntryKey(_: c.Ptr, key: c_uint, _: c_uint, _: c_uint, data: c.Opt) callconv(.c) c_int {
    const w = Window.from(data);
    const down = 0xff54;
    const up = 0xff52;
    const escape = 0xff1b;
    switch (key) {
        down, up => {
            if (c.gtk_widget_get_visible(w.popover) == 0) return 0;
            const row = c.gtk_list_box_get_selected_row(w.choices);
            const i = if (row) |r| c.gtk_list_box_row_get_index(r) else -1;
            var next = if (key == down) i + 1 else i - 1;
            if (i == -1 and key == up) {
                next = 0;
                while (c.gtk_list_box_get_row_at_index(w.choices, next + 1) != null) next += 1;
            }
            if (next >= 0) c.gtk_list_box_select_row(w.choices, c.gtk_list_box_get_row_at_index(w.choices, next)) else c.gtk_list_box_unselect_all(w.choices);
            return 1;
        },
        escape => {
            w.hideChoices();
            w.editing = false;
            if (w.view()) |v| {
                w.show(v);
                _ = c.gtk_widget_grab_focus(v);
            }
            return 1;
        },
        else => return 0,
    }
}

fn onEntryFocus(_: c.Ptr, data: c.Opt) callconv(.c) void {
    // クリックによるカーソル移動が済んでから全体を選ぶ
    _ = c.g_timeout_add(20, selectAll, data);
}

fn selectAll(data: c.Opt) callconv(.c) c_int {
    const w = Window.alive(data) orelse return 0;
    if (!w.editing) c.gtk_editable_select_region(w.entry, 0, -1);
    return 0;
}

fn onEntryBlur(_: c.Ptr, data: c.Opt) callconv(.c) void {
    const w = Window.from(data);
    if (w.closing) return;
    w.hideChoices();
    _ = c.g_timeout_add(20, settleLater, w); // 次の入力先が決まってから
}

fn settleLater(data: c.Opt) callconv(.c) c_int {
    if (Window.alive(data)) |w| w.settle();
    return 0;
}

// ---------------------------------------------------------------------------
// タブとページの出来事

pub fn windowOf(v: c.Ptr) ?*Window {
    return @ptrCast(@alignCast(c.g_object_get_data(v, "window")));
}

/// 読み込み前のタブでは、これから開くアドレスを返す。
pub fn uriOf(v: c.Ptr) ?c.Str {
    if (c.g_object_get_data(v, "sleeping")) |s| return @ptrCast(s);
    return c.webkit_web_view_get_uri(v);
}

/// 読み込み前のタブでは、前回の題名を履歴から出す。
pub fn titleOf(v: c.Ptr) []const u8 {
    if (c.webkit_web_view_get_title(v)) |t| if (t[0] != 0) return std.mem.span(t);
    const uri = std.mem.span(uriOf(v) orelse return "");
    return if (app.history.by_url.get(uri)) |i| app.history.list.items[i].title else uri;
}

/// すべてのウィンドウの表示を、今の状態に合わせ直す。
pub fn showAll() void {
    for (app.windows.items) |w| if (w.view()) |v| w.show(v);
}

fn wake(v: c.Ptr) void {
    const s: c.Str = @ptrCast(c.g_object_get_data(v, "sleeping") orelse return);
    const uri = join(&.{std.mem.span(s)});
    defer a.free(uri);
    c.g_object_set_data(v, "sleeping", null);
    c.webkit_web_view_load_uri(v, uri);
}

/// タブはアイコンだけなので、題名は吹き出しと読み上げで伝える。
fn nameTab(v: c.Ptr, title: c.Str) void {
    c.gtk_widget_set_tooltip_text(c.g_object_get_data(v, "tab").?, title);
    c.gtk_accessible_update_property(c.g_object_get_data(v, "icon").?, 4, title, @as(c_int, -1)); // 4 は読み上げる名前
}

fn onStoredIcon(db: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    const v = data.?;
    defer c.g_object_unref(v);
    const f = c.webkit_favicon_database_get_favicon_finish(db.?, r, null) orelse return;
    defer c.g_object_unref(f);
    if (windowOf(v) != null and c.g_object_get_data(v, "sleeping") != null) c.gtk_image_set_from_paintable(c.g_object_get_data(v, "icon").?, f);
}

fn onTabClose(_: c.Ptr, data: c.Opt) callconv(.c) void {
    const w = windowOf(data.?) orelse return;
    // 閉じる印は表示中のタブにしか見えない。ほかのタブでは、押した人は切り替えたいだけ
    if (w.view() != data) return c.gtk_notebook_set_current_page(w.book, c.gtk_notebook_page_num(w.book, data.?));
    w.closeTab(data.?);
}

fn onTabMiddle(_: c.Ptr, _: c_int, _: f64, _: f64, data: c.Opt) callconv(.c) void {
    if (windowOf(data.?)) |w| w.closeTab(data.?);
}

fn onViewClose(v: c.Ptr, _: c.Opt) callconv(.c) void {
    if (windowOf(v)) |w| w.closeTab(v);
}

fn onSwitchPage(_: c.Ptr, v: c.Ptr, _: c_uint, data: c.Opt) callconv(.c) void {
    const w = Window.from(data);
    w.editing = false;
    w.hideChoices();
    c.gtk_search_bar_set_search_mode(w.find_bar, 0);
    wake(v);
    w.show(v);
    ext.switched(w, v);
}

fn refresh(v: c.Ptr) void {
    const w = windowOf(v) orelse return;
    if (w.view() == v) w.show(v);
}

fn onUri(v: c.Ptr, _: c.Ptr, _: c.Opt) callconv(.c) void {
    refresh(v);
}

fn onProgress(v: c.Ptr, _: c.Ptr, _: c.Opt) callconv(.c) void {
    refresh(v);
}

fn onTitle(v: c.Ptr, _: c.Ptr, _: c.Opt) callconv(.c) void {
    const w = windowOf(v) orelse return;
    const title = c.webkit_web_view_get_title(v) orelse "";
    const text: c.Str = if (title[0] != 0) title else "無題";
    nameTab(v, text);
    ext.navigated(w, v, 9);
    // 題名は読み込み完了の後に届くことがある。直前の訪問の題名を直す
    if (!w.private and title[0] != 0 and c.webkit_web_view_is_loading(v) == 0) {
        const uri = std.mem.span(c.webkit_web_view_get_uri(v) orelse "");
        if (app.history.by_url.get(uri)) |i| {
            const e = app.history.list.items[i];
            if (!std.mem.eql(u8, e.title, std.mem.span(title)) and now() - e.time < 10) recordVisit(uri, std.mem.span(title), e.time);
        }
    }
    if (w.view() == v) w.show(v);
}

fn onFavicon(v: c.Ptr, _: c.Ptr, _: c.Opt) callconv(.c) void {
    if (windowOf(v) == null) return;
    const icon = c.g_object_get_data(v, "icon").?;
    if (c.webkit_web_view_get_favicon(v)) |f| {
        c.gtk_image_set_from_paintable(icon, f);
    } else {
        c.gtk_image_set_from_icon_name(icon, "text-html-symbolic");
    }
}

/// 音を出しているタブと、音を消したタブに印を付ける。
fn onSound(v: c.Ptr, _: c.Ptr, _: c.Opt) callconv(.c) void {
    if (windowOf(v) == null) return;
    const sound = c.g_object_get_data(v, "sound").?;
    const muted = c.webkit_web_view_get_is_muted(v) != 0;
    c.gtk_image_set_from_icon_name(sound, if (muted) "audio-volume-muted-symbolic" else "audio-volume-high-symbolic");
    c.gtk_widget_set_visible(sound, @intFromBool(muted or c.webkit_web_view_is_playing_audio(v) != 0));
}

/// 自前の画面だけを透かす。一般のサイトは白い背景を前提に作られているので不透明にする。
fn seeThrough(v: c.Ptr, on: bool) void {
    const x: f32 = if (on) 0 else 1;
    c.webkit_web_view_set_background_color(v, &.{ x, x, x, x });
}

fn onLoadChanged(v: c.Ptr, event: c_int, _: c.Opt) callconv(.c) void {
    const w = windowOf(v) orelse return;
    c.g_object_set_data(v, "sleeping", null); // 拡張機能が先に別のページを開いた場合
    refresh(v);
    if (event == 2) {
        const uri = std.mem.span(c.webkit_web_view_get_uri(v) orelse "");
        seeThrough(v, std.mem.startsWith(u8, uri, "kagari:"));
        c.webkit_web_view_set_zoom_level(v, app.zooms.get(address.host(uri)) orelse 1);
    }
    ext.navigated(w, v, event);
    if (w.private) return;
    if (event == 2) { // 表示する URL が確定した
        c.g_object_set_data(v, "committed", v);
        saveSession();
    }
    // ダウンロードになった移動も「完了」は届くが、ページは変わっていないので数えない
    if (event == 3 and c.g_object_get_data(v, "committed") != null) {
        c.g_object_set_data(v, "committed", null);
        const uri = std.mem.span(c.webkit_web_view_get_uri(v) orelse return);
        if (!address.isWeb(uri) or c.g_object_get_data(v, "failed") != null) {
            c.g_object_set_data(v, "failed", null);
            return;
        }
        const title = if (c.webkit_web_view_get_title(v)) |t| std.mem.span(t) else "";
        recordVisit(uri, title, now());
    }
}

fn showFailure(v: c.Ptr, uri: c.Str, reason: []const u8, offer_http: bool) void {
    const html = pages.failure(a, std.mem.span(uri), reason, offer_http) catch oom();
    defer a.free(html);
    const z = join(&.{html});
    defer a.free(z);
    c.g_object_set_data(v, "failed", v); // 失敗した読み込みは履歴に残さない
    c.webkit_web_view_load_alternate_html(v, z, uri, null);
}

fn onLoadFailed(v: c.Ptr, _: c_int, uri: c.Str, e: *c.GError, _: c.Opt) callconv(.c) c_int {
    // 利用者による中止と、ダウンロードへの切り替えは失敗ではない
    if (e.domain == c.webkit_network_error_quark() and e.code == 302) return 1;
    if (e.domain == c.webkit_policy_error_quark() and e.code == 102) return 1;
    showFailure(v, uri, std.mem.span(e.message), true);
    return 1;
}

fn onTlsFailed(v: c.Ptr, uri: c.Str, _: c.Ptr, _: c_int, _: c.Opt) callconv(.c) c_int {
    showFailure(v, uri, "サイトの証明書を確認できません。通信が盗み見られるおそれがあるため、接続を中止しました。", false);
    return 1;
}

const Crash = struct { view: c.Ptr, uri: [:0]u8 };

fn onCrashed(v: c.Ptr, _: c_int, _: c.Opt) callconv(.c) void {
    // 終了の通知の中で読み込むと最初の描画が抜けるので、処理が戻ってから表示する。
    // それまでに URL が about:blank へ変わるため、ここで控えておく
    const uri = c.webkit_web_view_get_uri(v) orelse return;
    const x = a.create(Crash) catch oom();
    x.* = .{ .view = c.g_object_ref(v), .uri = join(&.{std.mem.span(uri)}) };
    _ = c.g_timeout_add(150, showCrash, x);
}

fn showCrash(data: c.Opt) callconv(.c) c_int {
    const x: *Crash = @ptrCast(@alignCast(data.?));
    if (windowOf(x.view) != null) showFailure(x.view, x.uri, "ページの処理が異常終了しました。", false);
    c.g_object_unref(x.view);
    a.free(x.uri);
    a.destroy(x);
    return 0;
}

fn onPolicy(v: c.Ptr, d: c.Ptr, kind: c_int, _: c.Opt) callconv(.c) c_int {
    if (kind == 2) {
        if (c.webkit_response_policy_decision_is_mime_type_supported(d) != 0) return 0;
        c.webkit_policy_decision_download(d);
        return 1;
    }
    if (kind != 0) return 0;
    const w = windowOf(v) orelse return 0;
    const action = c.webkit_navigation_policy_decision_get_navigation_action(d);
    const uri = c.webkit_uri_request_get_uri(c.webkit_navigation_action_get_request(action));
    const s = std.mem.span(uri);
    const scheme = s[0 .. std.mem.indexOfScalar(u8, s, ':') orelse 0];
    const known = [_][]const u8{ "http", "https", "about", "blob", "data", "file", "kagari", "javascript", "webkit", ext.scheme };
    for (known) |k| {
        if (std.ascii.eqlIgnoreCase(scheme, k)) break;
    } else {
        // mailto: や magnet: は対応するアプリに渡す。勝手な起動を防ぐため操作があったときだけ
        c.webkit_policy_decision_ignore(d);
        if (c.webkit_navigation_action_is_user_gesture(action) != 0) {
            const l = c.gtk_uri_launcher_new(uri);
            c.gtk_uri_launcher_launch(l, w.gtk, null, null, null);
            c.g_object_unref(l);
        }
        return 1;
    }
    const button = c.webkit_navigation_action_get_mouse_button(action);
    const ctrl = c.webkit_navigation_action_get_modifiers(action) & (1 << 2) != 0;
    if (button == 2 or (button == 1 and ctrl)) {
        c.webkit_policy_decision_ignore(d);
        _ = w.addTab(uri, false);
        return 1;
    }
    return 0;
}

fn onCreate(v: c.Ptr, _: c.Ptr, _: c.Opt) callconv(.c) c.Opt {
    const w = windowOf(v) orelse return null;
    const n = c.g_object_new(
        c.webkit_web_view_get_type(),
        "related-view",
        v,
        "settings",
        app.settings,
        "user-content-manager",
        ext.content(w.private),
        @as(?*anyopaque, null),
    );
    w.attach(n, true, null);
    seeThrough(n, false); // サイトが開いた空のページは、読み込みの通知なしに書き込まれることがある
    return n;
}

fn onEnterFullscreen(v: c.Ptr, _: c.Opt) callconv(.c) c_int {
    if (windowOf(v)) |w| c.gtk_notebook_set_show_tabs(w.book, 0);
    return 0;
}

fn onLeaveFullscreen(v: c.Ptr, _: c.Opt) callconv(.c) c_int {
    if (windowOf(v)) |w| c.gtk_notebook_set_show_tabs(w.book, 1);
    return 0;
}

fn onPermission(v: c.Ptr, req: c.Ptr, _: c.Opt) callconv(.c) c_int {
    const w = windowOf(v) orelse return 0;
    const kinds = [_][2][:0]const u8{
        .{ "WebKitGeolocationPermissionRequest", "現在地の利用" },
        .{ "WebKitNotificationPermissionRequest", "通知の表示" },
        .{ "WebKitUserMediaPermissionRequest", "カメラ・マイク・画面の利用" },
        .{ "WebKitDeviceInfoPermissionRequest", "接続されたカメラとマイクの一覧の取得" },
        .{ "WebKitClipboardPermissionRequest", "クリップボードの読み取り" },
        .{ "WebKitPointerLockPermissionRequest", "マウスポインターの固定" },
        .{ "WebKitMediaKeySystemPermissionRequest", "保護された動画の再生" },
        .{ "WebKitWebsiteDataAccessPermissionRequest", "他のサイト内での Cookie の利用" },
    };
    const name = std.mem.span(c.g_type_name_from_instance(req));
    const what = for (kinds) |k| {
        if (std.mem.eql(u8, k[0], name)) break k[1];
    } else {
        c.webkit_permission_request_deny(req);
        return 1;
    };
    const uri: []const u8 = if (c.webkit_web_view_get_uri(v)) |u| std.mem.span(u) else "";
    const text = join(&.{ address.host(uri), " が「", what, "」を求めています。" });
    defer a.free(text);
    ask(w, "このサイトに許可しますか？", text, "許可", onPermissionAnswer, c.g_object_ref(req));
    return 1;
}

fn onPermissionAnswer(dialog: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    if (c.gtk_alert_dialog_choose_finish(dialog.?, r, null) == 1) {
        c.webkit_permission_request_allow(data.?);
    } else {
        c.webkit_permission_request_deny(data.?);
    }
    c.g_object_unref(data.?);
}

/// 「やめる」と yes の 2 択。yes が選ばれると番号 1 が返る。
pub fn ask(w: *Window, title: c.Str, detail: c.Str, yes: c.Str, done: c.AsyncReady, data: c.Opt) void {
    const d = c.gtk_alert_dialog_new("%s", title);
    c.gtk_alert_dialog_set_detail(d, detail);
    const buttons = [_]?c.Str{ "やめる", yes, null };
    c.gtk_alert_dialog_set_buttons(d, &buttons);
    c.gtk_alert_dialog_set_cancel_button(d, 0);
    c.gtk_alert_dialog_set_default_button(d, 0);
    c.gtk_alert_dialog_choose(d, w.gtk, null, done, data);
    c.g_object_unref(d);
}

// ---------------------------------------------------------------------------
// 通知とダウンロード

fn onStatusTimer(data: c.Opt) callconv(.c) c_int {
    const w = Window.from(data);
    w.status_timer = 0;
    c.gtk_widget_set_visible(w.status, 0);
    return 0;
}

fn onStatusClose(_: c.Ptr, data: c.Opt) callconv(.c) void {
    Window.from(data).hideStatus();
}

fn onStatusOpen(_: c.Ptr, data: c.Opt) callconv(.c) void {
    const w = Window.from(data);
    const file = c.g_file_new_for_path(w.status_path orelse return);
    const l = c.gtk_file_launcher_new(file);
    c.gtk_file_launcher_open_containing_folder(l, w.gtk, null, null, null);
    c.g_object_unref(l);
    c.g_object_unref(file);
}

pub fn frontWindow() ?*Window {
    const active = c.gtk_application_get_active_window(app.gtk);
    for (app.windows.items) |w| if (active == w.gtk) return w;
    return if (app.windows.items.len > 0) app.windows.items[0] else null;
}

fn onDownload(_: c.Ptr, d: c.Ptr, _: c.Opt) callconv(.c) void {
    c.g_application_hold(app.gtk); // ウィンドウを閉じても、終わるまでは続ける
    c.connect(d, "decide-destination", &onDestination, null);
    c.connect(d, "notify::estimated-progress", &onDownloadProgress, null);
    c.connect(d, "failed", &onDownloadFailed, null);
    c.connect(d, "finished", &onDownloadFinished, null);
}

fn onDestination(d: c.Ptr, suggested: c.Str, _: c.Opt) callconv(.c) c_int {
    // サーバーが付けた名前なので、フォルダの指定や隠しファイル名を取り除く
    var name = join(&.{std.mem.trim(u8, std.mem.span(suggested), " .")});
    defer a.free(name);
    for (name) |*ch| if (ch.* == '/' or ch.* < 0x20) {
        ch.* = '_';
    };
    if (name.len == 0) {
        a.free(name);
        name = join(&.{"download"});
    }
    const special = c.g_get_user_special_dir(2);
    const home = std.mem.span(c.g_get_home_dir());
    const dir = if (special) |s| join(&.{std.mem.span(s)}) else join(&.{ home, "/Downloads" });
    defer a.free(dir);
    _ = c.g_mkdir_with_parents(dir, 0o755);

    const path = freePath(dir, name);
    defer a.free(path);
    c.webkit_download_set_destination(d, path);
    return 1;
}

/// 同じ名前のファイルを上書きしない置き場所。
fn freePath(dir: []const u8, name: []const u8) [:0]u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len;
    const stem = if (std.mem.endsWith(u8, name[0..dot], ".tar")) dot - 4 else dot;
    var path = join(&.{ dir, "/", name });
    var n: u32 = 1;
    while (c.g_file_test(path, 1 << 4) != 0) : (n += 1) {
        var num: [16]u8 = undefined;
        const tag = std.fmt.bufPrint(&num, " ({d})", .{n}) catch unreachable;
        a.free(path);
        path = join(&.{ dir, "/", name[0..stem], tag, name[stem..] });
    }
    return path;
}

/// 通知に「フォルダを開く」を付ける。path は w が持つ。
fn offerFolder(w: *Window, path: [:0]u8) void {
    if (w.status_path) |p| a.free(p);
    w.status_path = path;
    c.gtk_widget_set_visible(w.status_open, 1);
}

fn baseName(d: c.Ptr) []const u8 {
    const p = std.mem.span(c.webkit_download_get_destination(d) orelse return "ファイル");
    return p[(std.mem.lastIndexOfScalar(u8, p, '/') orelse return p) + 1 ..];
}

fn onDownloadProgress(d: c.Ptr, _: c.Ptr, _: c.Opt) callconv(.c) void {
    const w = frontWindow() orelse return;
    var num: [16]u8 = undefined;
    const pct: u32 = @intFromFloat(std.math.clamp(c.webkit_download_get_estimated_progress(d), 0, 1) * 100);
    const text = join(&.{ "ダウンロード中 ", std.fmt.bufPrint(&num, "{d}% ", .{pct}) catch unreachable, baseName(d) });
    defer a.free(text);
    w.sayFor(text, 0);
}

fn onDownloadFailed(d: c.Ptr, e: *c.GError, _: c.Opt) callconv(.c) void {
    c.g_object_set_data(d, "failed", d);
    const w = frontWindow() orelse return;
    const text = join(&.{ "ダウンロードできませんでした: ", baseName(d), "（", std.mem.span(e.message), "）" });
    defer a.free(text);
    w.sayFor(text, 0);
}

fn onDownloadFinished(d: c.Ptr, _: c.Opt) callconv(.c) void {
    defer c.g_application_release(app.gtk);
    if (c.g_object_get_data(d, "failed") != null) return;
    const w = frontWindow() orelse return;
    const text = join(&.{ "ダウンロードしました: ", baseName(d) });
    defer a.free(text);
    w.sayFor(text, 0);
    const path = join(&.{std.mem.span(c.webkit_download_get_destination(d) orelse return)});
    offerFolder(w, path);
    if (std.mem.endsWith(u8, path, ".xpi") and !w.private) ext.install(w, path);
}

// ---------------------------------------------------------------------------
// ページ内検索

fn onFindChanged(e: c.Ptr, data: c.Opt) callconv(.c) void {
    const v = Window.from(data).view() orelse return;
    const f = c.webkit_web_view_get_find_controller(v);
    const text = c.gtk_editable_get_text(e);
    if (text[0] == 0) return c.webkit_find_controller_search_finish(f);
    c.webkit_find_controller_search(f, text, 1 | 1 << 4, 1000); // 大文字小文字を区別せず、端で折り返す
}

fn onFindNext(_: c.Ptr, data: c.Opt) callconv(.c) void {
    if (Window.from(data).view()) |v| c.webkit_find_controller_search_next(c.webkit_web_view_get_find_controller(v));
}

fn onFindPrevious(_: c.Ptr, data: c.Opt) callconv(.c) void {
    if (Window.from(data).view()) |v| c.webkit_find_controller_search_previous(c.webkit_web_view_get_find_controller(v));
}

fn onFindToggled(_: c.Ptr, _: c.Ptr, data: c.Opt) callconv(.c) void {
    if (Window.from(data).view()) |v| c.webkit_find_controller_search_finish(c.webkit_web_view_get_find_controller(v));
}

// ---------------------------------------------------------------------------
// 操作 (メニューとショートカット)

const Handler = *const fn (*Window) void;

const actions = [_]struct { c.Str, Handler }{
    .{ "new-tab", struct {
        fn f(w: *Window) void {
            _ = w.addTab(address.home, true);
            w.askAddress();
        }
    }.f },
    .{ "new-window", struct {
        fn f(_: *Window) void {
            openWindow(false);
        }
    }.f },
    .{ "private-window", struct {
        fn f(_: *Window) void {
            openWindow(true);
        }
    }.f },
    .{ "close-tab", struct {
        fn f(w: *Window) void {
            if (w.view()) |v| w.closeTab(v);
        }
    }.f },
    .{ "reopen-tab", struct {
        fn f(w: *Window) void {
            const uri = app.closed.pop() orelse return w.say("開き直せるタブはありません");
            defer a.free(uri);
            _ = w.addTab(uri, true);
        }
    }.f },
    .{ "next-tab", struct {
        fn f(w: *Window) void {
            w.step(1);
        }
    }.f },
    .{ "previous-tab", struct {
        fn f(w: *Window) void {
            w.step(-1);
        }
    }.f },
    .{ "address", struct {
        fn f(w: *Window) void {
            w.askAddress();
        }
    }.f },
    .{ "back", struct {
        fn f(w: *Window) void {
            if (w.view()) |v| c.webkit_web_view_go_back(v);
        }
    }.f },
    .{ "forward", struct {
        fn f(w: *Window) void {
            if (w.view()) |v| c.webkit_web_view_go_forward(v);
        }
    }.f },
    .{ "reload", struct {
        fn f(w: *Window) void {
            const v = w.view() orelse return;
            if (c.webkit_web_view_is_loading(v) != 0) c.webkit_web_view_stop_loading(v) else c.webkit_web_view_reload(v);
        }
    }.f },
    .{ "reload-all", struct {
        fn f(w: *Window) void {
            if (w.view()) |v| c.webkit_web_view_reload_bypass_cache(v);
        }
    }.f },
    .{ "home", struct {
        fn f(w: *Window) void {
            w.navigate(address.home);
        }
    }.f },
    .{ "bookmark", toggleBookmark },
    .{ "bookmarks", struct {
        fn f(w: *Window) void {
            _ = w.addTab("kagari://app/bookmarks", true);
        }
    }.f },
    .{ "history", struct {
        fn f(w: *Window) void {
            _ = w.addTab("kagari://app/history", true);
        }
    }.f },
    .{ "find", struct {
        fn f(w: *Window) void {
            c.gtk_search_bar_set_search_mode(w.find_bar, 1);
            _ = c.gtk_widget_grab_focus(w.find_entry);
        }
    }.f },
    .{ "find-next", struct {
        fn f(w: *Window) void {
            onFindNext(w.find_entry, w);
        }
    }.f },
    .{ "find-previous", struct {
        fn f(w: *Window) void {
            onFindPrevious(w.find_entry, w);
        }
    }.f },
    .{ "zoom-in", struct {
        fn f(w: *Window) void {
            zoom(w, 1.1);
        }
    }.f },
    .{ "zoom-out", struct {
        fn f(w: *Window) void {
            zoom(w, 1.0 / 1.1);
        }
    }.f },
    .{ "zoom-reset", struct {
        fn f(w: *Window) void {
            zoom(w, 0);
        }
    }.f },
    .{ "fullscreen", struct {
        fn f(w: *Window) void {
            if (c.gtk_window_is_fullscreen(w.gtk) != 0) c.gtk_window_unfullscreen(w.gtk) else c.gtk_window_fullscreen(w.gtk);
        }
    }.f },
    .{ "print", struct {
        fn f(w: *Window) void {
            const op = c.webkit_print_operation_new(w.view() orelse return);
            _ = c.webkit_print_operation_run_dialog(op, w.gtk);
            c.g_object_unref(op);
        }
    }.f },
    .{ "inspect", struct {
        fn f(w: *Window) void {
            if (w.view()) |v| c.webkit_web_inspector_show(c.webkit_web_view_get_inspector(v));
        }
    }.f },
    .{ "clear-data", clearData },
    .{ "extensions", ext.openPanel },
    .{ "account", sync.openAccount },
    .{ "update-lists", updateLists },
    .{ "device-tabs", struct {
        fn f(w: *Window) void {
            _ = w.addTab("kagari://app/tabs", true);
        }
    }.f },
    .{ "mute", struct {
        fn f(w: *Window) void {
            if (w.view()) |v| c.webkit_web_view_set_is_muted(v, @intFromBool(c.webkit_web_view_get_is_muted(v) == 0));
        }
    }.f },
    .{ "save-image", struct {
        fn f(w: *Window) void {
            const v = w.view() orelse return;
            c.webkit_web_view_get_snapshot(v, 1, 0, null, onPageImage, w);
        }
    }.f },
};

const accels = [_][3]c.Str{
    .{ "win.new-tab", "<Control>t", "" },
    .{ "win.new-window", "<Control>n", "" },
    .{ "win.private-window", "<Control><Shift>n", "" },
    .{ "win.close-tab", "<Control>w", "" },
    .{ "win.reopen-tab", "<Control><Shift>t", "" },
    .{ "win.next-tab", "<Control>Tab", "<Control>Page_Down" },
    .{ "win.previous-tab", "<Control><Shift>Tab", "<Control>Page_Up" },
    .{ "win.address", "<Control>l", "F6" },
    .{ "win.back", "<Alt>Left", "" },
    .{ "win.forward", "<Alt>Right", "" },
    .{ "win.reload", "<Control>r", "F5" },
    .{ "win.reload-all", "<Control><Shift>r", "" },
    .{ "win.home", "<Alt>Home", "" },
    .{ "win.bookmark", "<Control>d", "" },
    .{ "win.bookmarks", "<Control><Shift>o", "" },
    .{ "win.history", "<Control>h", "" },
    .{ "win.find", "<Control>f", "" },
    .{ "win.find-next", "<Control>g", "F3" },
    .{ "win.find-previous", "<Control><Shift>g", "<Shift>F3" },
    .{ "win.zoom-in", "<Control>plus", "<Control>semicolon" },
    .{ "win.zoom-out", "<Control>minus", "" },
    .{ "win.zoom-reset", "<Control>0", "" },
    .{ "win.fullscreen", "F11", "" },
    .{ "win.print", "<Control>p", "" },
    .{ "win.inspect", "F12", "<Control><Shift>i" },
    .{ "win.extensions", "<Control><Shift>a", "" },
    .{ "win.mute", "<Control>m", "" },
    .{ "win.go-tab(1)", "<Control>1", "<Alt>1" },
    .{ "win.go-tab(2)", "<Control>2", "<Alt>2" },
    .{ "win.go-tab(3)", "<Control>3", "<Alt>3" },
    .{ "win.go-tab(4)", "<Control>4", "<Alt>4" },
    .{ "win.go-tab(5)", "<Control>5", "<Alt>5" },
    .{ "win.go-tab(6)", "<Control>6", "<Alt>6" },
    .{ "win.go-tab(7)", "<Control>7", "<Alt>7" },
    .{ "win.go-tab(8)", "<Control>8", "<Alt>8" },
    .{ "win.go-tab(9)", "<Control>9", "<Alt>9" },
};

fn installActions(w: *Window) void {
    inline for (actions) |x| {
        const act = c.g_simple_action_new(x[0], null);
        const cb = struct {
            fn call(_: c.Ptr, _: c.Opt, data: c.Opt) callconv(.c) void {
                x[1](Window.from(data));
            }
        }.call;
        c.connect(act, "activate", &cb, w);
        c.g_action_map_add_action(w.gtk, act);
        c.g_object_unref(act);
    }
    const ads = c.g_simple_action_new_stateful("block-ads", null, c.g_variant_new_boolean(@intFromBool(app.block_ads)));
    c.connect(ads, "activate", &onToggleAds, w);
    c.g_action_map_add_action(w.gtk, ads);
    c.g_object_unref(ads);
    const engine = c.g_simple_action_new_stateful("search", @constCast("s"), c.g_variant_new_string(for (address.engines) |e| {
        if (e.url.ptr == address.search.ptr) break e.id;
    } else ""));
    c.connect(engine, "activate", &onSearchEngine, null);
    c.g_action_map_add_action(w.gtk, engine);
    c.g_object_unref(engine);
    const go = c.g_simple_action_new("go-tab", @constCast("i"));
    c.connect(go, "activate", &onGoTab, w);
    c.g_action_map_add_action(w.gtk, go);
    c.g_object_unref(go);
}

/// Ctrl+1 から Ctrl+8 はその番号のタブ、Ctrl+9 は最後のタブ。
fn onGoTab(_: c.Ptr, n: c.Opt, data: c.Opt) callconv(.c) void {
    const w = Window.from(data);
    const i = c.g_variant_get_int32(n.?);
    const count = c.gtk_notebook_get_n_pages(w.book);
    if (i != 9 and i > count) return;
    c.gtk_notebook_set_current_page(w.book, if (i == 9) count - 1 else i - 1);
    _ = c.gtk_widget_grab_focus(w.view().?);
}

/// name は一覧の id か、検索語を後ろに付けて使うアドレス。
fn useSearch(name: []const u8) void {
    for (address.engines) |e| {
        if (std.mem.eql(u8, e.id, name)) address.search = e.url;
    }
    if (address.isWeb(name)) address.search = join(&.{name});
}

fn onSearchEngine(_: c.Ptr, id: c.Opt, _: c.Opt) callconv(.c) void {
    const name = std.mem.span(c.g_variant_get_string(id.?, null));
    useSearch(name);
    writeFile(app.config_dir, "/search", name);
    // どのウィンドウのメニューにも、選んだものを示す
    for (app.windows.items) |w| c.g_simple_action_set_state(c.g_action_map_lookup_action(w.gtk, "search").?, c.g_variant_new_string(@ptrCast(name.ptr)));
}

fn onPageImage(v: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    const w = Window.alive(data) orelse return;
    const t = c.webkit_web_view_get_snapshot_finish(v.?, r, null) orelse return w.say("ページを画像にできませんでした");
    defer c.g_object_unref(t);
    const dir = if (c.g_get_user_special_dir(6)) |d| join(&.{std.mem.span(d)}) else join(&.{ std.mem.span(c.g_get_home_dir()), "/Pictures" });
    defer a.free(dir);
    _ = c.g_mkdir_with_parents(dir, 0o755);
    const host = address.host(std.mem.span(c.webkit_web_view_get_uri(v.?) orelse ""));
    const name = join(&.{ if (host.len > 0) host else "kagari", ".png" });
    defer a.free(name);
    std.mem.replaceScalar(u8, name, ':', '_');
    const path = freePath(dir, name);
    if (c.gdk_texture_save_to_png(t, path) == 0) {
        a.free(path);
        return w.say("画像を保存できませんでした");
    }
    const text = join(&.{ "画像を保存しました: ", path[dir.len + 1 ..] });
    defer a.free(text);
    w.say(text);
    offerFolder(w, path);
}

fn buildMenu() c.Ptr {
    const sections = [_][]const [2]c.Str{
        &.{ .{ "新しいタブ", "win.new-tab" }, .{ "新しいウィンドウ", "win.new-window" }, .{ "新しいプライベートウィンドウ", "win.private-window" } },
        &.{ .{ "ブックマーク", "win.bookmarks" }, .{ "履歴", "win.history" }, .{ "閉じたタブを開く", "win.reopen-tab" } },
        &.{ .{ "Firefox アカウント…", "win.account" }, .{ "ほかの端末のタブ", "win.device-tabs" } },
        &.{ .{ "ページ内検索", "win.find" }, .{ "拡大", "win.zoom-in" }, .{ "縮小", "win.zoom-out" }, .{ "元の大きさ", "win.zoom-reset" }, .{ "印刷…", "win.print" }, .{ "ページを画像で保存", "win.save-image" }, .{ "タブの音を消す・戻す", "win.mute" } },
        &.{ .{ "拡張機能…", "win.extensions" }, .{ "広告ブロック", "win.block-ads" }, .{ "広告ブロック一覧を取得・更新", "win.update-lists" }, .{ "閲覧データを消去…", "win.clear-data" }, .{ "開発者ツール", "win.inspect" } },
        &.{ .{ "最小化", "window.minimize" }, .{ "最大化", "window.toggle-maximized" }, .{ "ウィンドウを閉じる", "window.close" } },
    };
    const menu = c.g_menu_new();
    for (sections) |items| {
        const s = c.g_menu_new();
        for (items) |i| c.g_menu_append(s, i[0], i[1]);
        if (std.mem.eql(u8, std.mem.span(items[0][1]), "win.extensions")) {
            const list = c.g_menu_new();
            for (address.engines) |e| {
                const action = join(&.{ "win.search::", e.id });
                defer a.free(action);
                c.g_menu_append(list, e.title, action);
            }
            c.g_menu_append_submenu(s, "検索先", list);
            c.g_object_unref(list);
        }
        c.g_menu_append_section(menu, null, s);
        c.g_object_unref(s);
    }
    return menu;
}

fn openWindow(private: bool) void {
    const w = Window.open(private);
    _ = w.addTab(address.home, true);
    c.gtk_window_present(w.gtk);
    w.askAddress();
}

fn zoom(w: *Window, by: f64) void {
    const v = w.view() orelse return;
    const z = if (by == 0) 1 else std.math.clamp(c.webkit_web_view_get_zoom_level(v) * by, 0.3, 5);
    c.webkit_web_view_set_zoom_level(v, z);
    const host = address.host(std.mem.span(c.webkit_web_view_get_uri(v) orelse return));
    if (w.private or host.len == 0) return;
    if (@abs(z - 1) < 0.01) {
        _ = app.zooms.remove(host);
    } else if (app.zooms.getPtr(host)) |p| {
        p.* = z;
    } else app.zooms.put(a, join(&.{host}), z) catch oom();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var it = app.zooms.iterator();
    while (it.next()) |e| {
        var buf: [32]u8 = undefined;
        for ([_][]const u8{ e.key_ptr.*, std.fmt.bufPrint(&buf, "\t{d:.3}\n", .{e.value_ptr.*}) catch unreachable }) |x| out.appendSlice(a, x) catch oom();
    }
    writeFile(app.data_dir, "/zoom.tsv", out.items);
}

fn loadZooms() void {
    const data = readFile(app.data_dir, "/zoom.tsv") orelse return;
    defer c.g_free(data.ptr);
    var it = std.mem.tokenizeScalar(u8, data, '\n');
    while (it.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const z = std.fmt.parseFloat(f64, line[tab + 1 ..]) catch continue;
        if (z >= 0.3 and z <= 5) app.zooms.put(a, join(&.{line[0..tab]}), z) catch oom();
    }
}

fn toggleBookmark(w: *Window) void {
    const v = w.view() orelse return;
    const uri = std.mem.span(c.webkit_web_view_get_uri(v) orelse return);
    if (!address.isWeb(uri)) return;
    if (app.bookmarks.has(uri)) {
        app.bookmarks.remove(uri);
        sync.unmarked(uri);
        w.say("ブックマークから外しました");
    } else {
        const title = if (c.webkit_web_view_get_title(v)) |t| std.mem.span(t) else "";
        app.bookmarks.put(uri, title, now()) catch oom();
        sync.marked(uri);
        w.say("ブックマークに追加しました");
    }
    saveStore(&app.bookmarks, "/bookmarks.tsv", std.math.maxInt(usize));
    w.show(v);
}

fn onToggleAds(act: c.Ptr, _: c.Opt, data: c.Opt) callconv(.c) void {
    app.block_ads = !app.block_ads;
    c.g_simple_action_set_state(act, c.g_variant_new_boolean(@intFromBool(app.block_ads)));
    applyFilter();
    if (app.block_ads) {
        const path = join(&.{ app.config_dir, "/adblock-off" });
        defer a.free(path);
        _ = c.g_unlink(path);
    } else {
        writeFile(app.config_dir, "/adblock-off", "");
    }
    Window.from(data).say(if (app.block_ads) "広告ブロックを有効にしました。再読み込みすると反映されます。" else "広告ブロックを無効にしました。再読み込みすると反映されます。");
}

fn clearData(w: *Window) void {
    ask(w, "閲覧データを消去しますか？", "履歴、Cookie、キャッシュ、サイトの保存データをすべて消します。多くのサイトでログインし直す必要があります。ブックマークは残ります。", "消去", onClearAnswer, w);
}

fn onClearAnswer(dialog: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    if (c.gtk_alert_dialog_choose_finish(dialog.?, r, null) != 1) return;
    app.history.clear();
    writeFile(app.data_dir, history_file, "");
    sync.forgetVisits();
    app.zooms.clearRetainingCapacity(); // どのサイトを見たかが残らないようにする
    writeFile(app.data_dir, "/zoom.tsv", "");
    while (app.closed.pop()) |u| a.free(u);
    const m = c.webkit_network_session_get_website_data_manager(app.session);
    c.webkit_website_data_manager_clear(m, (1 << 12) - 1, 0, null, null, null);
    if (Window.alive(data)) |w| w.say("閲覧データを消去しました");
}

// ---------------------------------------------------------------------------

export fn main(argc: c_int, argv: [*]?[*:0]u8) c_int {
    c.g_set_prgname(app_id);
    c.g_set_application_name("kagari");
    app.gtk = c.gtk_application_new(app_id, 1 << 3); // HANDLES_COMMAND_LINE
    c.connect(app.gtk, "startup", &onStartup, null);
    c.connect(app.gtk, "command-line", &onCommandLine, null);
    return c.g_application_run(app.gtk, argc, argv);
}
