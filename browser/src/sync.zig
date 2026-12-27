//! Firefox アカウントへのログインと、Firefox Sync (storage 1.5) との同期。
//!
//! 通信は裏のスレッドで上から順に行う。画面や履歴に触るのは主スレッドだけで、
//! 受け渡しは Job に入れた写しで行う。
//! 他の端末の記録を壊さないよう、次の決まりを守る。
//! - ブックマークを消すのは、利用者が kagari で外したものだけ。手元に無いことを理由に消さない
//! - 履歴は自分の記録だけを足し、他の端末の記録は書き換えない
//! - サーバーにまだ何も無いときは、新しく作らずに止まる
const std = @import("std");
const a = std.heap.c_allocator;
const Value = std.json.Value;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const P256 = std.crypto.ecc.P256;
const Aes256 = std.crypto.core.aes.Aes256;
const Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;
const b64 = std.base64.standard;
const b64url = std.base64.url_safe_no_pad;

const address = @import("address.zig");
const c = @import("c.zig");
const ext = @import("ext.zig");
const main = @import("main.zig");
const store = @import("store.zig");
const join = store.join;
const Out = std.ArrayList(u8);
const Err = error{ Network, SignedOut, NoKey, Empty, Unsupported, BadData, Busy, OutOfMemory };

/// Firefox (デスクトップ版) の公開 id。kagari 専用のものは Mozilla からまだ受け取っていない。
const client_id = "5882386c6d801776";
const scope = "https://identity.mozilla.com/apps/oldsync";
const world = "kagari-account";
const every_ms = 10 * 60 * 1000;

extern fn getentropy(p: [*]u8, n: usize) c_int;
extern fn getenv(name: c.Str) ?c.Str;

fn random(buf: []u8) void {
    if (getentropy(buf.ptr, buf.len) != 0) @panic("乱数を得られません");
}

// ---------------------------------------------------------------------------
// 状態 (主スレッドだけが触る)

const Account = struct {
    email: []const u8 = "",
    refresh: []const u8 = "",
    kid: []const u8 = "",
    key: []const u8 = "", // 同期の鍵 64 バイトの base64
    device: []const u8 = "", // Mozilla 側の端末 id
    client: []const u8 = "", // 同期の記録での端末 id
    sync_id: []const u8 = "",
    marks_seen: []const u8 = "0",
    history_seen: []const u8 = "0",
    tabs_sent: []const u8 = "", // 最後に送ったタブ一覧のハッシュ
    client_sent: []const u8 = "0",
    last: []const u8 = "0", // 最後に同期が済んだ時刻
};

pub const Page = struct { url: []const u8, title: []const u8, time: i64 };
pub const Device = struct { name: []const u8, tabs: []const Page };

const account_file = "/account.json";
const visits_file = "/sync-visits.tsv";
const removed_file = "/sync-removed.tsv";
const base_file = "/sync-bookmarks.tsv";

var memory: std.heap.ArenaAllocator = .init(a); // account の文字列
var account: ?Account = null;
var visits: store.Store = .init(a); // まだ送っていない訪問
var removed: store.Store = .init(a); // まだ伝えていないブックマークの削除
var base: store.Store = .init(a); // 前回の同期でサーバーにあったブックマーク
var others: std.heap.ArenaAllocator = .init(a); // 他の端末のタブ
var others_list: []const Device = &.{};
var busy = false;
var loud: ?*anyopaque = null; // 結果を知らせるウィンドウ
var again = false;
var not_before: i64 = 0; // サーバーに待つよう言われた時刻

const Flow = struct { state: [22]u8, verifier: [43]u8, secret: [32]u8, email: []const u8 = "" };
var flow: ?Flow = null;
var flow_memory: std.heap.ArenaAllocator = .init(a);

fn now() i64 {
    return @divTrunc(c.g_get_real_time(), 1_000_000);
}

pub fn start() void {
    const data = main.readFile(main.app.data_dir, account_file) orelse return;
    defer c.g_free(data.ptr);
    const m = memory.allocator();
    // 型を指定した読み込みは 128 ビット浮動小数の関数を要求し、musl では結合できない
    const saved = std.json.parseFromSliceLeaky(Value, m, data, .{ .allocate = .alloc_always }) catch return;
    var x: Account = .{};
    inline for (comptime std.meta.fieldNames(Account)) |f| @field(x, f) = text(get(saved, f));
    if (x.refresh.len == 0) return;
    account = x;
    main.readInto(&visits, visits_file);
    main.readInto(&removed, removed_file);
    main.readInto(&base, base_file);
    begin();
}

var timer: c_uint = 0;

fn begin() void {
    if (timer == 0) timer = c.g_timeout_add(every_ms, onTimer, null);
    soon();
}

fn onTimer(_: c.Opt) callconv(.c) c_int {
    if (account == null) {
        timer = 0;
        return 0;
    }
    run(null);
    return 1;
}

/// 起動やブックマークの変更の少しあとに、まとめて同期する。
fn soon() void {
    if (again) return;
    again = true;
    _ = c.g_timeout_add(3000, onSoon, null);
}

fn onSoon(_: c.Opt) callconv(.c) c_int {
    if (busy) return 1;
    again = false;
    run(null);
    return 0;
}

pub fn signedIn() bool {
    return account != null;
}

pub fn visited(url: []const u8, title: []const u8, time: i64) void {
    if (account == null) return;
    visits.put(url, title, time) catch return;
    if (visits.by_url.get(url)) |i| main.appendLine(&visits, visits.list.items[i], visits_file);
}

pub fn unmarked(url: []const u8) void {
    if (account == null) return;
    removed.put(url, "", now()) catch return;
    main.saveStore(&removed, removed_file, std.math.maxInt(usize));
    soon();
}

pub fn marked(url: []const u8) void {
    if (account == null) return;
    removed.remove(url);
    main.saveStore(&removed, removed_file, std.math.maxInt(usize));
    soon();
}

pub fn forgetVisits() void {
    visits.clear();
    main.writeFile(main.app.data_dir, visits_file, "");
}

pub fn devices() []const Device {
    return others_list;
}

fn save() void {
    const x = account orelse return;
    const json = std.json.Stringify.valueAlloc(a, x, .{}) catch return;
    defer a.free(json);
    main.writeFile(main.app.data_dir, account_file, json);
}

// ---------------------------------------------------------------------------
// ログイン

/// 試験では KAGARI_FXA に手元の代役サーバーを指定する。
fn root(real: []const u8) []const u8 {
    return if (getenv("KAGARI_FXA")) |x| std.mem.span(x) else real;
}

pub fn openAccount(w: *main.Window) void {
    const x = account orelse return signIn(w);
    const when = std.fmt.parseInt(i64, x.last, 10) catch 0;
    const ago = @divTrunc(now() - when, 60);
    var buf: [64]u8 = undefined;
    const last = if (busy) "同期しています" else if (when == 0) "まだ同期していません" else if (ago < 1) "最後の同期: たった今" else if (ago < 60)
        std.fmt.bufPrint(&buf, "最後の同期: {d} 分前", .{ago}) catch unreachable
    else if (ago < 1440)
        std.fmt.bufPrint(&buf, "最後の同期: {d} 時間前", .{@divTrunc(ago, 60)}) catch unreachable
    else
        std.fmt.bufPrint(&buf, "最後の同期: {d} 日前", .{@divTrunc(ago, 1440)}) catch unreachable;
    const detail = join(&.{ last, "\nブックマーク、履歴、開いているタブを同期します。ログアウトしても、この PC のブックマークと履歴は残ります。" });
    defer a.free(detail);
    const title = join(&.{if (x.email.len > 0) x.email else "Firefox アカウント"});
    defer a.free(title);
    const d = c.gtk_alert_dialog_new("%s", title.ptr);
    c.gtk_alert_dialog_set_detail(d, detail);
    const buttons = [_]?c.Str{ "閉じる", "ログアウト", "今すぐ同期", null };
    c.gtk_alert_dialog_set_buttons(d, &buttons);
    c.gtk_alert_dialog_set_cancel_button(d, 0);
    c.gtk_alert_dialog_set_default_button(d, 2);
    c.gtk_alert_dialog_choose(d, w.gtk, null, onAccountAnswer, w);
    c.g_object_unref(d);
}

fn onAccountAnswer(dialog: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    switch (c.gtk_alert_dialog_choose_finish(dialog.?, r, null)) {
        1 => signOut(data),
        2 => if (main.Window.alive(data)) |w| {
            w.say(if (account == null) "ログインしていません" else "同期しています…");
            loud = w;
            if (!busy) run(w);
        },
        else => {},
    }
}

fn signIn(w: *main.Window) void {
    if (w.private) return w.say("プライベートウィンドウではログインできません");
    var f: Flow = .{ .state = undefined, .verifier = undefined, .secret = undefined };
    var raw: [32]u8 = undefined;
    random(raw[0..16]);
    _ = b64url.Encoder.encode(&f.state, raw[0..16]);
    random(&raw);
    _ = b64url.Encoder.encode(&f.verifier, &raw);
    const public = while (true) { // 範囲外の値はほぼ出ないが、出たら引き直す
        random(&f.secret);
        break (P256.basePoint.mul(f.secret, .big) catch continue).affineCoordinates();
    };
    var x: [43]u8 = undefined;
    var y: [43]u8 = undefined;
    _ = b64url.Encoder.encode(&x, &public.x.toBytes(.big));
    _ = b64url.Encoder.encode(&y, &public.y.toBytes(.big));
    const jwk = join(&.{ "{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"", &x, "\",\"y\":\"", &y, "\"}" });
    defer a.free(jwk);
    var jwk64: [256]u8 = undefined;
    var hash: [32]u8 = undefined;
    Sha256.hash(&f.verifier, &hash, .{});
    var challenge: [43]u8 = undefined;
    _ = b64url.Encoder.encode(&challenge, &hash);
    const uri = join(&.{
        root("https://accounts.firefox.com"), "/authorization?context=oauth_webchannel_v1&service=sync&action=email&response_type=code&access_type=offline",
        "&client_id=" ++ client_id ++ "&scope=https%3A%2F%2Fidentity.mozilla.com%2Fapps%2Foldsync%20profile",
        "&state=", &f.state, "&code_challenge_method=S256&code_challenge=", &challenge,
        "&keys_jwk=", b64url.Encoder.encode(&jwk64, jwk),
    });
    defer a.free(uri);
    _ = flow_memory.reset(.free_all);
    flow = f;

    // 専用の受け口。隔離した領域で、アカウントのサイトでだけ動く。拡張機能もこのタブには入れない
    const m = c.webkit_user_content_manager_new();
    const allow = [_]?c.Str{ if (getenv("KAGARI_FXA") == null) "https://accounts.firefox.com/*" else "http://127.0.0.1/*", null };
    const script = c.webkit_user_script_new_for_world(
        \\addEventListener("WebChannelMessageToChrome", e => webkit.messageHandlers.account
        \\  .postMessage(typeof e.detail === "string" ? e.detail : JSON.stringify(e.detail))
        \\  .then(r => r && dispatchEvent(new CustomEvent("WebChannelMessageToContent", { detail: r }))), true);
    , 1, 0, world, &allow, null);
    c.webkit_user_content_manager_add_script(m, script);
    c.webkit_user_script_unref(script);
    _ = c.webkit_user_content_manager_register_script_message_handler_with_reply(m, "account", world);
    c.connect(m, "script-message-with-reply-received::account", &onMessage, null);
    const v = w.newView(m);
    w.attach(v, true, null);
    c.webkit_web_view_load_uri(v, uri);
}

fn onMessage(_: c.Ptr, value: c.Ptr, reply: c.Ptr, _: c.Opt) callconv(.c) c_int {
    const raw = c.jsc_value_to_string(value);
    defer c.g_free(raw);
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const answer = respond(arena.allocator(), std.mem.span(raw));
    const z = join(&.{answer});
    defer a.free(z);
    const s = c.jsc_value_new_string(c.jsc_value_get_context(value), z);
    defer c.g_object_unref(s);
    c.webkit_script_message_reply_return_value(reply, s);
    return 1;
}

/// アカウントのページからの知らせに答える。空文字列は「返事なし」。
fn respond(m: std.mem.Allocator, raw: []const u8) []const u8 {
    const p = std.json.parseFromSliceLeaky(Value, m, raw, .{}) catch return "";
    const message = get(p, "message");
    const command = text(get(message, "command"));
    const data = get(message, "data");
    const Is = struct {
        fn f(x: []const u8, y: []const u8) bool {
            return std.mem.eql(u8, x, y);
        }
    };
    var result: []const u8 = "{\"ok\":true}";
    if (Is.f(command, "fxaccounts:fxa_status")) {
        result = "{\"signedInUser\":null,\"clientId\":\"" ++ client_id ++
            "\",\"capabilities\":{\"choose_what_to_sync\":false,\"pairing\":false,\"multiService\":false,\"engines\":[\"bookmarks\",\"history\",\"tabs\"]}}";
    } else if (Is.f(command, "fxaccounts:login") or Is.f(command, "fxaccounts:oauth_login") or Is.f(command, "fxaccounts:can_link_account")) {
        if (flow) |*f| {
            const keep = flow_memory.allocator();
            if (text(get(data, "email")).len > 0) f.email = keep.dupe(u8, text(get(data, "email"))) catch "";
            // 自分が始めたログインの続きであることを確かめる
            if (Is.f(command, "fxaccounts:oauth_login") and Is.f(text(get(data, "state")), &f.state)) finishSignIn(f.*, text(get(data, "code")));
        }
    } else return "";
    var o: Out = .empty;
    add(m, &o, "{\"id\":") catch return "";
    addStr(m, &o, text(get(p, "id"))) catch return "";
    add(m, &o, ",\"message\":{\"command\":") catch return "";
    addStr(m, &o, command) catch return "";
    add(m, &o, ",\"messageId\":") catch return "";
    addStr(m, &o, text(get(message, "messageId"))) catch return "";
    add(m, &o, ",\"data\":") catch return "";
    add(m, &o, result) catch return "";
    add(m, &o, "}}") catch return "";
    return o.items;
}

fn finishSignIn(f: Flow, code: []const u8) void {
    if (code.len == 0) return;
    if (busy) return if (main.frontWindow()) |w| w.say("前の同期が終わっていません。少し待ってから、もう一度ログインしてください。");
    // 以前のアカウントの控えが混ざらないよう、何も無い状態から始める
    clearFiles();
    const j = Job.make() catch return;
    const m = j.arena.allocator();
    var raw: [9]u8 = undefined;
    random(&raw);
    j.account = .{
        .email = m.dupe(u8, f.email) catch return,
        .client = encode(m, b64url, &raw) catch return,
    };
    j.code = m.dupe(u8, code) catch return;
    j.verifier = m.dupe(u8, &f.verifier) catch return;
    j.secret = f.secret;
    flow = null;
    loud = main.frontWindow();
    launch(j);
}

fn signOut(data: c.Opt) void {
    const x = account orelse return;
    if (Job.make()) |j| {
        const m = j.arena.allocator();
        j.account = dupeAccount(m, x) catch x;
        c.g_thread_unref(c.g_thread_new("kagari-logout", leave, j));
    } else |_| {}
    forgetAccount();
    if (main.Window.alive(data)) |w| w.say("ログアウトしました。ブックマークと履歴はこの PC に残っています。");
}

fn forgetAccount() void {
    account = null;
    _ = memory.reset(.free_all);
    others_list = &.{};
    _ = others.reset(.free_all);
    clearFiles();
    const path = join(&.{ main.app.data_dir, account_file });
    defer a.free(path);
    _ = c.g_unlink(path);
}

fn clearFiles() void {
    for ([_]*store.Store{ &visits, &removed, &base }) |s| s.clear();
    for ([_][]const u8{ visits_file, removed_file, base_file }) |name| {
        const path = join(&.{ main.app.data_dir, name });
        defer a.free(path);
        _ = c.g_unlink(path);
    }
}

fn dupeAccount(m: std.mem.Allocator, x: Account) !Account {
    var y = x;
    inline for (comptime std.meta.fieldNames(Account)) |f| @field(y, f) = try m.dupe(u8, @field(x, f));
    return y;
}

// ---------------------------------------------------------------------------
// 1 回の同期

const Bundle = struct { enc: [32]u8, mac: [32]u8 };

const Job = struct {
    arena: std.heap.ArenaAllocator,
    account: Account = .{},
    // ログインのときだけ
    code: []const u8 = "",
    verifier: []const u8 = "",
    secret: [32]u8 = @splat(0),
    // 主スレッドで取った写し
    name: []const u8 = "",
    tabs: []const Page = &.{},
    marks: []const Page = &.{},
    visits: []const Page = &.{},
    removed: []const Page = &.{},
    base: []const Page = &.{},
    // 結果
    err: ?Err = null,
    keep: bool = false, // 続けて使える account になった
    tabs_done: bool = false,
    devices: []const Device = &.{},
    marks_done: bool = false,
    marks_in: []const Page = &.{},
    marks_out: []const Page = &.{},
    new_base: []const Page = &.{},
    visits_done: bool = false,
    visits_in: []const Page = &.{},
    wait: i64 = 0,
    // 通信
    soup: c.Ptr = undefined,
    access: []const u8 = "",
    endpoint: []const u8 = "",
    hawk_id: []const u8 = "",
    hawk_key: []const u8 = "",
    skew: i64 = 0,
    keys: Value = .null,

    fn make() !*Job {
        const j = try a.create(Job);
        j.* = .{ .arena = .init(a) };
        return j;
    }
    fn free(j: *Job) void {
        std.crypto.secureZero(u8, &j.secret);
        j.arena.deinit();
        a.destroy(j);
    }
};

fn dupeDevices(m: std.mem.Allocator, from: []const Device) ![]const Device {
    const out = try m.alloc(Device, from.len);
    for (out, from) |*d, x| {
        const tabs = try m.alloc(Page, x.tabs.len);
        for (tabs, x.tabs) |*t, y| t.* = .{ .url = try m.dupe(u8, y.url), .title = try m.dupe(u8, y.title), .time = y.time };
        d.* = .{ .name = try m.dupe(u8, x.name), .tabs = tabs };
    }
    return out;
}

fn copy(m: std.mem.Allocator, s: *const store.Store) ![]const Page {
    const out = try m.alloc(Page, s.list.items.len);
    for (out, s.list.items) |*p, e| p.* = .{ .url = try m.dupe(u8, e.url), .title = try m.dupe(u8, e.title), .time = e.time };
    return out;
}

fn run(w: ?*main.Window) void {
    const x = account orelse return;
    if (busy or (w == null and now() < not_before)) return;
    const j = Job.make() catch return;
    j.account = dupeAccount(j.arena.allocator(), x) catch return j.free();
    launch(j);
}

fn launch(j: *Job) void {
    fill(j) catch return j.free();
    busy = true;
    c.g_thread_unref(c.g_thread_new("kagari-sync", work, j));
}

fn fill(j: *Job) !void {
    const m = j.arena.allocator();
    j.name = try std.mem.concat(m, u8, &.{ "kagari (", std.mem.span(c.g_get_host_name()), ")" });
    j.marks = try copy(m, &main.app.bookmarks);
    j.visits = try copy(m, &visits);
    j.removed = try copy(m, &removed);
    j.base = try copy(m, &base);
    var tabs: std.ArrayList(Page) = .empty;
    for (main.app.windows.items) |w| {
        if (w.private) continue;
        for (0..@intCast(c.gtk_notebook_get_n_pages(w.book))) |i| {
            const v = c.gtk_notebook_get_nth_page(w.book, @intCast(i)) orelse continue;
            const uri = std.mem.span(main.uriOf(v) orelse continue);
            if (!address.isWeb(uri)) continue;
            try tabs.append(m, .{ .url = try m.dupe(u8, uri), .title = try m.dupe(u8, main.titleOf(v)), .time = now() });
        }
    }
    j.tabs = tabs.items;
}

fn work(data: c.Opt) callconv(.c) c.Opt {
    const j: *Job = @ptrCast(@alignCast(data.?));
    j.soup = c.soup_session_new_with_options("timeout", @as(c_uint, 30), @as(?*anyopaque, null));
    all(j) catch |e| {
        j.err = e;
    };
    c.g_object_unref(j.soup);
    _ = c.g_idle_add(apply, j);
    return null;
}

/// ログアウトの後始末。失敗しても、手元の鍵はもう消えている。
fn leave(data: c.Opt) callconv(.c) c.Opt {
    const j: *Job = @ptrCast(@alignCast(data.?));
    defer j.free();
    j.soup = c.soup_session_new_with_options("timeout", @as(c_uint, 30), @as(?*anyopaque, null));
    defer c.g_object_unref(j.soup);
    const m = j.arena.allocator();
    if (j.account.device.len > 0) {
        const body = std.mem.concat(m, u8, &.{ "{\"id\":\"", j.account.device, "\"}" }) catch return null;
        _ = api(j, "/account/device/destroy", j.account.refresh, body) catch {};
    }
    const body = std.mem.concat(m, u8, &.{ "{\"client_id\":\"" ++ client_id ++ "\",\"token\":\"", j.account.refresh, "\"}" }) catch return null;
    _ = api(j, "/oauth/destroy", "", body) catch {};
    return null;
}

/// 主スレッドに戻り、結果を画面と保存ファイルに反映する。
fn apply(data: c.Opt) callconv(.c) c_int {
    const j: *Job = @ptrCast(@alignCast(data.?));
    busy = false;
    const w = main.Window.alive(loud);
    loud = null;
    not_before = now() + j.wait;
    // 通信している間にログアウトしたら、結果を捨てる
    if (account == null and j.code.len == 0) {
        j.free();
        return 0;
    }
    if (j.keep) {
        if (j.err == null) j.account.last = std.fmt.allocPrint(j.arena.allocator(), "{d}", .{now()}) catch "0";
        const fresh = account == null or j.code.len > 0;
        account = null;
        _ = memory.reset(.free_all);
        account = dupeAccount(memory.allocator(), j.account) catch null;
        save();
        if (fresh) begin();
    }
    if (j.marks_done) {
        for (j.marks_in) |p| if (!main.app.bookmarks.has(p.url) and !removed.has(p.url)) main.app.bookmarks.put(p.url, p.title, p.time) catch {};
        for (j.marks_out) |p| main.app.bookmarks.remove(p.url);
        for (j.removed) |p| removed.remove(p.url);
        base.clear();
        for (j.new_base) |p| base.put(p.url, "", 0) catch {};
        const everything = std.math.maxInt(usize);
        if (j.marks_in.len + j.marks_out.len > 0) main.saveStore(&main.app.bookmarks, "/bookmarks.tsv", everything);
        main.saveStore(&removed, removed_file, everything);
        main.saveStore(&base, base_file, everything);
        main.showAll();
    }
    if (j.visits_done) {
        for (j.visits) |p| if (visits.by_url.get(p.url)) |i| {
            if (visits.list.items[i].time <= p.time) visits.remove(p.url);
        };
        main.saveStore(&visits, visits_file, std.math.maxInt(usize));
        main.addHistory(j.visits_in);
    }
    if (j.err) |e| {
        const message = switch (e) {
            error.SignedOut => "Firefox アカウントにログインし直してください（パスワードの変更などで、ログインが切れています）",
            error.NoKey => "同期の鍵を受け取れませんでした。パスキーなどではなく、パスワードを使ってログインしてください。",
            error.Empty => "このアカウントには同期データがまだありません。先に Firefox などで一度同期してください。",
            error.Unsupported => "サーバーの同期データの形式に、kagari は対応していません",
            error.BadData => "同期データを読み取れませんでした",
            error.Busy => "ほかの端末が同期中でした。あとで自動でやり直します。",
            error.Network, error.OutOfMemory => "Firefox アカウントと通信できませんでした",
        };
        // 定期の同期の失敗は、利用者の操作が必要なときだけ知らせる
        if (w orelse if (e == error.SignedOut) main.frontWindow() else null) |x| x.say(message);
    } else if (w) |x| x.say(if (j.code.len > 0) "Firefox アカウントにログインし、同期しました" else "同期しました");
    if (j.tabs_done) {
        others_list = &.{};
        _ = others.reset(.free_all);
        others_list = dupeDevices(others.allocator(), j.devices) catch &.{};
    }
    j.free();
    return 0;
}

// ---------------------------------------------------------------------------
// ここから下は裏のスレッドで動く。Job のほかには触らない

fn all(j: *Job) Err!void {
    const m = j.arena.allocator();
    if (j.code.len > 0) try exchange(j) else {
        const r = try parsed(j, try api(j, "/oauth/token", "", try std.mem.concat(m, u8, &.{ "{\"client_id\":\"" ++ client_id ++ "\",\"grant_type\":\"refresh_token\",\"scope\":\"" ++ scope ++ "\",\"refresh_token\":\"", j.account.refresh, "\"}" })));
        j.access = text(get(r, "access_token"));
    }
    if (j.access.len == 0) return error.BadData;
    j.keep = true;
    if (j.account.device.len == 0) register(j) catch {}; // 端末の一覧に出ないだけで、同期はできる

    // 保存先と、その合言葉をもらう
    const bearer = try zcat(m, &.{ "Bearer ", j.access });
    const r = try send(j, "GET", try zcat(m, &.{ root("https://token.services.mozilla.com"), "/1.0/sync/1.5" }), &.{ .{ "Authorization", bearer }, .{ "X-KeyID", try zcat(m, &.{j.account.kid}) } }, null);
    if (r.status == 401) return error.SignedOut;
    if (r.status != 200) return error.Network;
    if (std.fmt.parseInt(i64, r.header("X-Timestamp"), 10) catch null) |t| j.skew = t - now();
    const token = try parsed(j, r);
    j.endpoint = text(get(token, "api_endpoint"));
    j.hawk_id = text(get(token, "id"));
    j.hawk_key = text(get(token, "key"));
    if (!std.mem.startsWith(u8, j.endpoint, "https://") and getenv("KAGARI_FXA") == null) return error.BadData;

    const g = try storage(j, "GET", "/storage/meta/global", null, "");
    if (g.status == 404) return error.Empty;
    const global = std.json.parseFromSliceLeaky(Value, m, text(get(try parsed(j, g), "payload")), .{}) catch return error.BadData;
    if (int(get(global, "storageVersion")) != 5) return error.Unsupported;
    const sync_id = text(get(global, "syncID"));
    if (!std.mem.eql(u8, sync_id, j.account.sync_id)) {
        // サーバーの中身が作り直された。前回との差を取ると、消えたように見えてしまう
        j.base = &.{};
        j.account.sync_id = sync_id;
        j.account.marks_seen = "0";
        j.account.history_seen = "0";
        j.account.tabs_sent = "";
        j.account.client_sent = "0";
    }
    const k = try storage(j, "GET", "/storage/crypto/keys", null, "");
    if (k.status == 404) return error.Empty;
    var master: [64]u8 = undefined;
    if ((b64.Decoder.calcSizeForSlice(j.account.key) catch 0) != 64) return error.BadData;
    b64.Decoder.decode(&master, j.account.key) catch return error.BadData;
    // ここで復号できないのは、ほかの端末でパスワードが変わり、鍵も変わったとき
    j.keys = unseal(m, .{ .enc = master[0..32].*, .mac = master[32..64].* }, try parsed(j, k)) catch return error.SignedOut;
    const times = try parsed(j, try storage(j, "GET", "/info/collections", null, ""));
    const declined = items(get(global, "declined"));

    try sendClient(j);
    if (!has(declined, "tabs")) try syncTabs(j);
    if (!has(declined, "bookmarks")) try syncMarks(j, get(times, "bookmarks"));
    if (!has(declined, "history")) try syncHistory(j);
}

fn has(list: []const Value, name: []const u8) bool {
    for (list) |v| if (std.mem.eql(u8, text(v), name)) return true;
    return false;
}

/// ログインで受け取った一度きりの番号を、長く使う鍵に替える。
fn exchange(j: *Job) Err!void {
    const m = j.arena.allocator();
    var body: Out = .empty;
    try add(m, &body, "{\"client_id\":\"" ++ client_id ++ "\",\"grant_type\":\"authorization_code\",\"code\":");
    try addStr(m, &body, j.code);
    try add(m, &body, ",\"code_verifier\":");
    try addStr(m, &body, j.verifier);
    try add(m, &body, "}");
    const r = try parsed(j, try api(j, "/oauth/token", "", body.items));
    j.access = text(get(r, "access_token"));
    j.account.refresh = text(get(r, "refresh_token"));
    if (j.account.refresh.len == 0) return error.BadData;
    if (get(r, "keys_jwe") == null) return error.NoKey;
    const clear = try openJwe(m, text(get(r, "keys_jwe")), j.secret);
    const all_keys = std.json.parseFromSliceLeaky(Value, m, clear, .{}) catch return error.BadData;
    const key = get(all_keys, scope);
    j.account.kid = text(get(key, "kid"));
    const raw = try decode(m, b64url, text(get(key, "k")));
    if (raw.len != 64 or j.account.kid.len == 0) return error.BadData;
    j.account.key = try encode(m, b64, raw);
}

fn openJwe(m: std.mem.Allocator, jwe: []const u8, secret: [32]u8) Err![]const u8 {
    var parts: [5][]const u8 = undefined;
    var it = std.mem.splitScalar(u8, jwe, '.');
    for (&parts) |*p| p.* = it.next() orelse return error.BadData;
    const header = std.json.parseFromSliceLeaky(Value, m, try decode(m, b64url, parts[0]), .{}) catch return error.BadData;
    if (parts[1].len != 0 or !std.mem.eql(u8, text(get(header, "alg")), "ECDH-ES") or !std.mem.eql(u8, text(get(header, "enc")), "A256GCM")) return error.BadData;
    const epk = get(header, "epk");
    const x = try decode(m, b64url, text(get(epk, "x")));
    const y = try decode(m, b64url, text(get(epk, "y")));
    const iv = try decode(m, b64url, parts[2]);
    const sealed = try decode(m, b64url, parts[3]);
    const tag = try decode(m, b64url, parts[4]);
    if (x.len != 32 or y.len != 32 or iv.len != 12 or tag.len != 16) return error.BadData;
    // fromSerializedAffineCoordinates は、曲線の上にない点を断る
    const peer = P256.fromSerializedAffineCoordinates(x[0..32].*, y[0..32].*, .big) catch return error.BadData;
    const shared = (peer.mul(secret, .big) catch return error.BadData).affineCoordinates().x.toBytes(.big);
    var h: Sha256 = .init(.{});
    h.update("\x00\x00\x00\x01");
    h.update(&shared);
    h.update("\x00\x00\x00\x07A256GCM" ++ "\x00\x00\x00\x00" ++ "\x00\x00\x00\x00" ++ "\x00\x00\x01\x00");
    const key = h.finalResult();
    const out = try m.alloc(u8, sealed.len);
    Gcm.decrypt(out, sealed, tag[0..16].*, parts[0], iv[0..12].*, key) catch return error.BadData;
    return out;
}

fn register(j: *Job) Err!void {
    const m = j.arena.allocator();
    var body: Out = .empty;
    try add(m, &body, "{\"type\":\"desktop\",\"name\":");
    try addStr(m, &body, j.name);
    try add(m, &body, "}");
    j.account.device = text(get(try parsed(j, try api(j, "/account/device", j.account.refresh, body.items)), "id"));
}

fn sendClient(j: *Job) Err!void {
    const m = j.arena.allocator();
    if (now() - (std.fmt.parseInt(i64, j.account.client_sent, 10) catch 0) < 7 * 86400) return;
    var o: Out = .empty;
    try add(m, &o, "{\"id\":");
    try addStr(m, &o, j.account.client);
    try add(m, &o, ",\"name\":");
    try addStr(m, &o, j.name);
    if (j.account.device.len > 0) {
        try add(m, &o, ",\"fxaDeviceId\":");
        try addStr(m, &o, j.account.device);
    }
    try add(m, &o, ",\"type\":\"desktop\",\"formfactor\":\"desktop\",\"os\":\"Linux\",\"application\":\"kagari\",\"version\":\"1\",\"protocols\":[\"1.5\"],\"commands\":[]}");
    try put(j, "clients", j.account.client, o.items, 180 * 86400);
    j.account.client_sent = try std.fmt.allocPrint(m, "{d}", .{now()});
}

fn syncTabs(j: *Job) Err!void {
    const m = j.arena.allocator();
    const all_tabs = try storage(j, "GET", "/storage/tabs?full=1", null, "");
    if (all_tabs.status != 404) {
        var list: std.ArrayList(Device) = .empty;
        for (items(try parsed(j, all_tabs))) |bso| {
            if (std.mem.eql(u8, text(get(bso, "id")), j.account.client)) continue;
            const v = unseal(m, try bundle(j, "tabs"), bso) catch continue;
            var pages: std.ArrayList(Page) = .empty;
            for (items(get(v, "tabs"))) |t| {
                const urls = items(get(t, "urlHistory"));
                if (urls.len == 0 or !address.isWeb(text(urls[0]))) continue;
                const title = text(get(t, "title"));
                try pages.append(m, .{ .url = text(urls[0]), .title = if (title.len > 0) title else text(urls[0]), .time = int(get(t, "lastUsed")) orelse 0 });
            }
            if (pages.items.len > 0) try list.append(m, .{ .name = text(get(v, "clientName")), .tabs = pages.items });
        }
        j.devices = list.items;
    }
    j.tabs_done = true;

    var o: Out = .empty;
    var h: std.hash.Wyhash = .init(0);
    try add(m, &o, "{\"id\":");
    try addStr(m, &o, j.account.client);
    try add(m, &o, ",\"clientName\":");
    try addStr(m, &o, j.name);
    try add(m, &o, ",\"tabs\":[");
    for (j.tabs[0..@min(j.tabs.len, 300)], 0..) |t, i| {
        h.update(t.url);
        try add(m, &o, if (i > 0) ",{\"title\":" else "{\"title\":");
        try addStr(m, &o, t.title);
        try add(m, &o, ",\"urlHistory\":[");
        try addStr(m, &o, t.url);
        try add(m, &o, try std.fmt.allocPrint(m, "],\"icon\":null,\"lastUsed\":{d}}}", .{t.time}));
    }
    try add(m, &o, "]}");
    // サーバーは 21 日で消すので、変わっていなくても日に 1 度は送る
    const mark = try std.fmt.allocPrint(m, "{x}-{d}", .{ h.final(), @divTrunc(now(), 86400) });
    if (std.mem.eql(u8, mark, j.account.tabs_sent)) return;
    try put(j, "tabs", j.account.client, o.items, 21 * 86400);
    j.account.tabs_sent = mark;
}

const Mark = struct { id: []const u8, url: []const u8, title: []const u8, parent: []const u8, time: i64 };
const Folder = struct { record: Value, children: std.ArrayList([]const u8), changed: bool = false };
const Set = std.StringHashMapUnmanaged(void);

fn setOf(m: std.mem.Allocator, pages: []const Page) !Set {
    var s: Set = .empty;
    for (pages) |p| try s.put(m, p.url, {});
    return s;
}

fn syncMarks(j: *Job, modified: ?Value) Err!void {
    const m = j.arena.allocator();
    const local = try setOf(m, j.marks);
    const before = try setOf(m, j.base);
    const gone = try setOf(m, j.removed);
    var changed = j.removed.len > 0;
    for (j.marks) |p| if (!before.contains(p.url)) {
        changed = true;
    };
    const seen = std.fmt.parseFloat(f64, j.account.marks_seen) catch 0;
    if (!changed and number(modified) <= seen) return;

    // サーバーにある記録をすべて読む
    var marks: std.ArrayList(Mark) = .empty;
    var folders: std.StringHashMapUnmanaged(Folder) = .empty;
    var since: []const u8 = "";
    var offset: []const u8 = "";
    const keys = try bundle(j, "bookmarks");
    while (true) {
        const path = try std.mem.concat(m, u8, &.{ "/storage/bookmarks?full=1&limit=1000", if (offset.len > 0) "&offset=" else "", offset });
        const r = try storage(j, "GET", path, null, since);
        if (r.status == 404) break;
        if (since.len == 0) since = r.header("X-Last-Modified");
        for (items(try parsed(j, r))) |bso| {
            // 1 件でも読めなければ中止する。欠けたまま進むと、消えたものと区別できない
            const v = try unseal(m, keys, bso);
            const id = text(get(bso, "id"));
            const kind = text(get(v, "type"));
            if (truth(get(v, "deleted"))) continue;
            if (std.mem.eql(u8, kind, "folder")) {
                var f: Folder = .{ .record = v, .children = .empty };
                for (items(get(v, "children"))) |x| try f.children.append(m, text(x));
                try folders.put(m, id, f);
            } else if (std.mem.eql(u8, kind, "bookmark")) {
                const url = text(get(v, "bmkUri"));
                if (!address.isWeb(url) or std.mem.indexOfAny(u8, url, " \t\r\n") != null) continue;
                try marks.append(m, .{ .id = id, .url = url, .title = text(get(v, "title")), .parent = text(get(v, "parentid")), .time = @divTrunc(int(get(v, "dateAdded")) orelse 0, 1000) });
            }
        }
        offset = r.header("X-Weave-Next-Offset");
        if (offset.len == 0) break;
    }

    var remote: Set = .empty;
    var fresh: std.ArrayList(Page) = .empty;
    var next: std.ArrayList(Page) = .empty;
    var kill: std.ArrayList(Mark) = .empty;
    for (marks.items) |x| {
        if (gone.contains(x.url)) {
            try kill.append(m, x);
            continue;
        }
        if ((try remote.getOrPut(m, x.url)).found_existing) continue;
        const p: Page = .{ .url = x.url, .title = x.title, .time = x.time };
        try next.append(m, p);
        if (!local.contains(x.url)) try fresh.append(m, p);
    }
    var lost: std.ArrayList(Page) = .empty;
    var up: std.ArrayList(Page) = .empty;
    for (j.marks) |p| if (!remote.contains(p.url)) {
        // 前回あったのにサーバーから消えたものは、他の端末で消された。
        // ただしサーバーが空なら、作り直しの途中とみなして手元のものを残す
        if (before.contains(p.url) and marks.items.len > 0) try lost.append(m, p) else try up.append(m, p);
    };

    // 1 回に 100 件までなので分けて送る。各回の中では、記録と親フォルダを必ずそろえる
    var ki: usize = 0;
    var ui: usize = 0;
    if (!folders.contains("unfiled")) ui = up.items.len; // 受け皿がまだ無ければ、足すのは次の機会にする
    while (ki < kill.items.len or ui < up.items.len) {
        var body: Out = .empty;
        try add(m, &body, "[");
        const kend = @min(ki + 30, kill.items.len);
        for (kill.items[ki..kend]) |x| {
            const dead = try std.mem.concat(m, u8, &.{ "{\"id\":\"", x.id, "\",\"deleted\":true}" });
            try addRecord(m, &body, keys, x.id, dead, 0);
            if (folders.getPtr(x.parent)) |f| {
                for (f.children.items, 0..) |id, i| if (std.mem.eql(u8, id, x.id)) {
                    _ = f.children.orderedRemove(i);
                    f.changed = true;
                    break;
                };
            }
        }
        const uend = @min(ui + 30, up.items.len);
        for (up.items[ui..uend]) |p| {
            var raw: [9]u8 = undefined;
            random(&raw);
            const id = try encode(m, b64url, &raw);
            var o: Out = .empty;
            try add(m, &o, try std.mem.concat(m, u8, &.{ "{\"id\":\"", id, "\",\"type\":\"bookmark\",\"parentid\":\"unfiled\",\"parentName\":\"unfiled\",\"hasDupe\":true,\"tags\":[],\"bmkUri\":" }));
            try addStr(m, &o, p.url);
            try add(m, &o, ",\"title\":");
            try addStr(m, &o, p.title);
            try add(m, &o, try std.fmt.allocPrint(m, ",\"dateAdded\":{d}}}", .{p.time * 1000}));
            try addRecord(m, &body, keys, id, o.items, 0);
            const f = folders.getPtr("unfiled").?;
            try f.children.append(m, id);
            f.changed = true;
            try next.append(m, p);
        }
        var it = folders.iterator();
        while (it.next()) |e| if (e.value_ptr.changed) {
            e.value_ptr.changed = false;
            try addRecord(m, &body, keys, e.key_ptr.*, try folderJson(m, e.value_ptr.*), 0);
        };
        try add(m, &body, "]");
        const r = try storage(j, "POST", "/storage/bookmarks?batch=true&commit=true", body.items, since);
        if (get(try parsed(j, r), "failed")) |x| if (x == .object and x.object.count() > 0) return error.BadData;
        since = r.header("X-Last-Modified");
        ki = kend;
        ui = uend;
    }
    j.marks_in = fresh.items;
    j.marks_out = lost.items;
    j.new_base = next.items;
    j.marks_done = true;
    if (since.len > 0) j.account.marks_seen = since;
}

/// 知らない項目を落とさないよう、children だけを差し替えて書き直す。
fn folderJson(m: std.mem.Allocator, f: Folder) Err![]const u8 {
    var o: Out = .empty;
    try add(m, &o, "{\"children\":[");
    for (f.children.items, 0..) |id, i| {
        if (i > 0) try add(m, &o, ",");
        try addStr(m, &o, id);
    }
    try add(m, &o, "]");
    var it = f.record.object.iterator();
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, "children")) continue;
        try add(m, &o, ",");
        try addStr(m, &o, e.key_ptr.*);
        try add(m, &o, ":");
        try add(m, &o, try std.json.Stringify.valueAlloc(m, e.value_ptr.*, .{}));
    }
    try add(m, &o, "}");
    return o.items;
}

fn syncHistory(j: *Job) Err!void {
    const m = j.arena.allocator();
    const keys = try bundle(j, "history");
    // shortcut: 1 回に読むのは新しい順に 2000 件まで。それより多い分は履歴に出ない。必要になったら offset で続きを読む
    const path = try std.mem.concat(m, u8, &.{ "/storage/history?full=1&sort=newest&limit=2000&newer=", j.account.history_seen });
    const r = try storage(j, "GET", path, null, "");
    var got: std.ArrayList(Page) = .empty;
    if (r.status != 404) for (items(try parsed(j, r))) |bso| {
        const v = unseal(m, keys, bso) catch continue;
        const url = text(get(v, "histUri"));
        if (!address.isWeb(url)) continue;
        var time: i64 = 0;
        for (items(get(v, "visits"))) |x| time = @max(time, @divTrunc(int(get(x, "date")) orelse 0, 1_000_000));
        if (time > 0) try got.append(m, .{ .url = url, .title = text(get(v, "title")), .time = time });
    };
    var i: usize = 0;
    while (i < j.visits.len) {
        const end = @min(i + 100, j.visits.len);
        var body: Out = .empty;
        try add(m, &body, "[");
        for (j.visits[i..end]) |p| {
            // 同じページには毎回同じ id を使い、サーバーの記録を増やさない
            var hash: [32]u8 = undefined;
            var h: Sha256 = .init(.{});
            h.update(j.account.client);
            h.update(p.url);
            h.final(&hash);
            const id = try encode(m, b64url, hash[0..9]);
            var o: Out = .empty;
            try add(m, &o, "{\"id\":");
            try addStr(m, &o, id);
            try add(m, &o, ",\"histUri\":");
            try addStr(m, &o, p.url);
            try add(m, &o, ",\"title\":");
            try addStr(m, &o, p.title);
            try add(m, &o, try std.fmt.allocPrint(m, ",\"visits\":[{{\"date\":{d},\"type\":1}}]}}", .{p.time * 1_000_000}));
            try addRecord(m, &body, keys, id, o.items, 60 * 86400);
        }
        try add(m, &body, "]");
        _ = try parsed(j, try storage(j, "POST", "/storage/history", body.items, ""));
        i = end;
    }
    j.visits_in = got.items;
    j.visits_done = true;
    const at = r.header("X-Last-Modified");
    if (at.len > 0) j.account.history_seen = at;
}

// ---------------------------------------------------------------------------
// 記録の暗号化

fn bundle(j: *Job, name: []const u8) Err!Bundle {
    const own = get(get(j.keys, "collections"), name);
    const pair = items(own orelse get(j.keys, "default"));
    if (pair.len != 2) return error.BadData;
    var b: Bundle = undefined;
    for ([_]*[32]u8{ &b.enc, &b.mac }, pair) |to, v| {
        if ((b64.Decoder.calcSizeForSlice(text(v)) catch 0) != 32) return error.BadData;
        b64.Decoder.decode(to, text(v)) catch return error.BadData;
    }
    return b;
}

fn unseal(m: std.mem.Allocator, k: Bundle, bso: Value) Err!Value {
    const p = std.json.parseFromSliceLeaky(Value, m, text(get(bso, "payload")), .{}) catch return error.BadData;
    const sealed64 = text(get(p, "ciphertext"));
    var mac: [32]u8 = undefined;
    Hmac.create(&mac, sealed64, &k.mac);
    var claimed: [32]u8 = undefined;
    const hex = text(get(p, "hmac"));
    if (hex.len != 64) return error.BadData;
    _ = std.fmt.hexToBytes(&claimed, hex) catch return error.BadData;
    if (!std.crypto.timing_safe.eql([32]u8, mac, claimed)) return error.BadData;
    const iv = try decode(m, b64, text(get(p, "IV")));
    const buf = try decode(m, b64, sealed64);
    if (iv.len != 16 or buf.len == 0 or buf.len % 16 != 0) return error.BadData;
    const aes = Aes256.initDec(k.enc);
    var last: [16]u8 = iv[0..16].*;
    var i: usize = 0;
    while (i < buf.len) : (i += 16) {
        const block: [16]u8 = buf[i..][0..16].*;
        var out: [16]u8 = undefined;
        aes.decrypt(&out, &block);
        for (buf[i..][0..16], out, last) |*to, x, y| to.* = x ^ y;
        last = block;
    }
    const pad = buf[buf.len - 1];
    if (pad == 0 or pad > 16) return error.BadData;
    return std.json.parseFromSliceLeaky(Value, m, buf[0 .. buf.len - pad], .{}) catch return error.BadData;
}

fn seal(m: std.mem.Allocator, k: Bundle, clear: []const u8) Err![]const u8 {
    const pad: u8 = @intCast(16 - clear.len % 16);
    const buf = try m.alloc(u8, clear.len + pad);
    @memcpy(buf[0..clear.len], clear);
    @memset(buf[clear.len..], pad);
    var iv: [16]u8 = undefined;
    random(&iv);
    const aes = Aes256.initEnc(k.enc);
    var last = iv;
    var i: usize = 0;
    while (i < buf.len) : (i += 16) {
        for (&last, buf[i..][0..16]) |*x, y| x.* ^= y;
        const block = last;
        aes.encrypt(&last, &block);
        buf[i..][0..16].* = last;
    }
    const sealed64 = try encode(m, b64, buf);
    var mac: [32]u8 = undefined;
    Hmac.create(&mac, sealed64, &k.mac);
    const hex = std.fmt.bytesToHex(mac, .lower);
    return std.mem.concat(m, u8, &.{ "{\"ciphertext\":\"", sealed64, "\",\"IV\":\"", try encode(m, b64, &iv), "\",\"hmac\":\"", &hex, "\"}" });
}

fn addRecord(m: std.mem.Allocator, o: *Out, k: Bundle, id: []const u8, clear: []const u8, ttl: i64) Err!void {
    if (o.items.len > 1) try add(m, o, ",");
    try add(m, o, "{\"id\":");
    try addStr(m, o, id);
    if (ttl > 0) try add(m, o, try std.fmt.allocPrint(m, ",\"ttl\":{d}", .{ttl}));
    try add(m, o, ",\"payload\":");
    try addStr(m, o, try seal(m, k, clear));
    try add(m, o, "}");
}

fn put(j: *Job, collection: []const u8, id: []const u8, clear: []const u8, ttl: i64) Err!void {
    const m = j.arena.allocator();
    var body: Out = .empty;
    try addRecord(m, &body, try bundle(j, collection), id, clear, ttl);
    const path = try std.mem.concat(m, u8, &.{ "/storage/", collection, "/", id });
    if ((try storage(j, "PUT", path, body.items, "")).status != 200) return error.Network;
}

// ---------------------------------------------------------------------------
// 通信

const Reply = struct {
    status: c_uint,
    body: []const u8,
    headers: c.Ptr,
    m: std.mem.Allocator,

    fn header(r: Reply, name: c.Str) []const u8 {
        const v = c.soup_message_headers_get_one(r.headers, name) orelse return "";
        return r.m.dupe(u8, std.mem.span(v)) catch "";
    }
};

fn send(j: *Job, method: c.Str, url: [:0]const u8, headers: []const [2]c.Str, body: ?[]const u8) Err!Reply {
    const msg = c.soup_message_new(method, url) orelse return error.BadData;
    c.g_object_set_data_full(j.soup, url, msg, &c.g_object_unref); // 応答のヘッダーを読み終えるまで持っておく
    c.soup_message_set_flags(msg, 1 << 1); // 転送先に鍵を渡さない
    const h = c.soup_message_get_request_headers(msg);
    for (headers) |x| c.soup_message_headers_append(h, x[0], x[1]);
    if (body) |b| {
        const bytes = c.g_bytes_new(b.ptr, b.len);
        defer c.g_bytes_unref(bytes);
        c.soup_message_set_request_body_from_bytes(msg, "application/json", bytes);
    }
    const bytes = c.soup_session_send_and_read(j.soup, msg, null, null) orelse return error.Network;
    defer c.g_bytes_unref(bytes);
    var n: usize = 0;
    const p = c.g_bytes_get_data(bytes, &n);
    const m = j.arena.allocator();
    const r: Reply = .{ .status = c.soup_message_get_status(msg), .body = if (p) |x| try m.dupe(u8, x[0..n]) else "", .headers = c.soup_message_get_response_headers(msg), .m = m };
    for ([_]c.Str{ "Retry-After", "X-Backoff", "X-Weave-Backoff" }) |name| {
        j.wait = @max(j.wait, @min(86400, std.fmt.parseInt(i64, r.header(name), 10) catch 0));
    }
    return r;
}

fn parsed(j: *Job, r: Reply) Err!Value {
    if (r.status != 200) return error.Network;
    return std.json.parseFromSliceLeaky(Value, j.arena.allocator(), r.body, .{}) catch error.BadData;
}

fn api(j: *Job, path: []const u8, bearer: []const u8, body: []const u8) Err!Reply {
    const m = j.arena.allocator();
    const url = try zcat(m, &.{ root("https://api.accounts.firefox.com"), "/v1", path });
    const auth = try zcat(m, &.{ "Bearer ", bearer });
    const r = try send(j, "POST", url, if (bearer.len > 0) &.{.{ "Authorization", auth }} else &.{}, body);
    // 4xx は、パスワードの変更や他の端末からの切断で、鍵が使えなくなったとき
    if (r.status == 400 or r.status == 401) return error.SignedOut;
    return r;
}

/// 保存先への要求。Hawk という方式で 1 件ずつ署名する。
fn storage(j: *Job, method: c.Str, path: []const u8, body: ?[]const u8, since: []const u8) Err!Reply {
    const m = j.arena.allocator();
    const url = try zcat(m, &.{ j.endpoint, path });
    var raw: [6]u8 = undefined;
    random(&raw);
    const header = try hawk(m, j.hawk_id, j.hawk_key, std.mem.span(method), url, body, now() + j.skew, try encode(m, b64url, &raw));
    var headers: [2][2]c.Str = .{ .{ "Authorization", header }, undefined };
    var n: usize = 1;
    if (since.len > 0) {
        headers[1] = .{ "X-If-Unmodified-Since", try zcat(m, &.{since}) };
        n = 2;
    }
    const r = try send(j, method, url, headers[0..n], body);
    return switch (r.status) {
        200, 404 => r,
        409, 412 => error.Busy,
        401 => error.SignedOut,
        else => error.Network,
    };
}

fn hawk(m: std.mem.Allocator, id: []const u8, key: []const u8, method: []const u8, url: []const u8, body: ?[]const u8, ts: i64, nonce: []const u8) Err![:0]const u8 {
    const at = (std.mem.indexOf(u8, url, "://") orelse return error.BadData) + 3;
    const slash = std.mem.indexOfScalarPos(u8, url, at, '/') orelse return error.BadData;
    const host = url[at..slash];
    const colon = std.mem.indexOfScalar(u8, host, ':') orelse host.len;
    const port = if (colon < host.len) host[colon + 1 ..] else if (std.mem.startsWith(u8, url, "https:")) "443" else "80";
    var hash: []const u8 = "";
    if (body) |b| {
        var h: Sha256 = .init(.{});
        h.update("hawk.1.payload\napplication/json\n");
        h.update(b);
        h.update("\n");
        hash = try encode(m, b64, &h.finalResult());
    }
    const time = try std.fmt.allocPrint(m, "{d}", .{ts});
    const plain = try std.mem.join(m, "\n", &.{ "hawk.1.header", time, nonce, method, url[slash..], host[0..colon], port, hash, "", "" });
    var mac: [32]u8 = undefined;
    Hmac.create(&mac, plain, key);
    return zcat(m, &.{ "Hawk id=\"", id, "\", ts=\"", time, "\", nonce=\"", nonce, "\"", if (hash.len > 0) ", hash=\"" else "", hash, if (hash.len > 0) "\"" else "", ", mac=\"", try encode(m, b64, &mac), "\"" });
}

// ---------------------------------------------------------------------------
// 小さな道具

const get = ext.get;
const text = ext.text;
const items = ext.items;
const int = ext.int;
const truth = ext.truth;

fn number(v: ?Value) f64 {
    const x = v orelse return 0;
    return switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => 0,
    };
}

fn zcat(m: std.mem.Allocator, parts: []const []const u8) Err![:0]const u8 {
    return std.mem.concatWithSentinel(m, u8, parts, 0);
}

fn encode(m: std.mem.Allocator, codecs: std.base64.Codecs, s: []const u8) Err![]const u8 {
    return codecs.Encoder.encode(try m.alloc(u8, codecs.Encoder.calcSize(s.len)), s);
}

fn decode(m: std.mem.Allocator, codecs: std.base64.Codecs, s: []const u8) Err![]u8 {
    const out = try m.alloc(u8, codecs.Decoder.calcSizeForSlice(s) catch return error.BadData);
    codecs.Decoder.decode(out, s) catch return error.BadData;
    return out;
}

fn add(m: std.mem.Allocator, o: *Out, s: []const u8) Err!void {
    try o.appendSlice(m, s);
}

fn addStr(m: std.mem.Allocator, o: *Out, s: []const u8) Err!void {
    // ページの題名などに壊れた UTF-8 が混ざっていても、JSON としては正しくする
    const valid = try m.dupe(u8, s);
    if (!std.unicode.utf8ValidateSlice(s)) for (valid) |*ch| if (ch.* >= 0x80) {
        ch.* = '?';
    };
    try add(m, o, try std.json.Stringify.valueAlloc(m, valid, .{}));
}

test hawk {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // Hawk の仕様書にある例 (ext だけは使わないので、値は独立に計算したもの)
    const h = try hawk(arena.allocator(), "dh37fgj492je", "werxhqb98rpaxn39848xrunpaw3489ruxnpa98w4rxn", "GET", "http://example.com:8000/resource/1?b=1&a=2", null, 1353832234, "j4h3g2");
    try std.testing.expectEqualStrings("Hawk id=\"dh37fgj492je\", ts=\"1353832234\", nonce=\"j4h3g2\", mac=\"nfp3t5BVkMvjhU3PrD0ftTp7NcVpETEX2HEi/Fo4S2g=\"", h);
}

test "記録の暗号化と改ざんの検出" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const m = arena.allocator();
    const k: Bundle = .{ .enc = @splat(7), .mac = @splat(9) };
    for ([_][]const u8{ "{\"a\":1}", "{\"id\":\"ちょうど\"}", "{\"x\":\"0123456789012345678901234\"}" }) |clear| {
        var o: Out = .empty;
        try add(m, &o, " ");
        try addRecord(m, &o, k, "x", clear, 0);
        const bso = try std.json.parseFromSliceLeaky(Value, m, o.items[1..], .{});
        const v = try unseal(m, k, bso);
        try std.testing.expectEqualStrings(clear, try std.json.Stringify.valueAlloc(m, v, .{}));
        try std.testing.expectError(error.BadData, unseal(m, .{ .enc = k.enc, .mac = @splat(8) }, bso));
    }
}
