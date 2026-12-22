//! 検索エンジン saguri との接続。
//!
//! 検索画面は子プロセスの `saguri serve` が Unix ソケットで提供し、saguri:// として表示する。
//! TCP ポートを開かないので、Web サイトや他の利用者から手元の索引は見えない。
const std = @import("std");
const c = @import("c.zig");
const store = @import("store.zig");

const a = std.heap.c_allocator;

pub const home = "saguri://app/";
const spawn_failed = "検索エンジン saguri を起動できません。kagari と同じ場所か PATH に saguri があるか確かめてください。";

var exe: ?[*:0]u8 = null;
var socket_path: [:0]u8 = undefined;
var server: c.Opt = null;

pub fn start() void {
    exe = locate();
    const dir = join(&.{ std.mem.span(c.g_get_user_runtime_dir()), "/kagari" });
    _ = c.g_mkdir_with_parents(dir, 0o700);
    var num: [16]u8 = undefined;
    const pid = std.fmt.bufPrint(&num, "{d}", .{c.getpid()}) catch unreachable;
    socket_path = join(&.{ dir, "/saguri-", pid, ".sock" });
    removeStale(dir);
    a.free(dir);
    ensure();
}

/// 異常終了した過去の kagari が残したソケットを消す。
fn removeStale(dir: [:0]const u8) void {
    const d = c.g_dir_open(dir, 0, null) orelse return;
    defer c.g_dir_close(d);
    while (c.g_dir_read_name(d)) |entry| {
        const name = std.mem.span(entry);
        if (!std.mem.startsWith(u8, name, "saguri-") or !std.mem.endsWith(u8, name, ".sock")) continue;
        const proc = join(&.{ "/proc/", name[7 .. name.len - 5] });
        defer a.free(proc);
        if (c.g_file_test(proc, 1 << 4) != 0) continue;
        const path = join(&.{ dir, "/", name });
        defer a.free(path);
        _ = c.g_unlink(path);
    }
}

pub fn stop() void {
    if (server) |p| c.g_subprocess_send_signal(p, 15);
    _ = c.g_unlink(socket_path);
}

pub fn join(parts: []const []const u8) [:0]u8 {
    const joined = std.mem.concat(a, u8, parts) catch @panic("メモリ不足");
    defer a.free(joined);
    return store.dupeZ(a, joined) catch @panic("メモリ不足");
}

/// 自分と同じディレクトリを先に探す。ビルドしたままの場所でも動かすため。
fn locate() ?[*:0]u8 {
    if (c.g_file_read_link("/proc/self/exe", null)) |self| {
        defer c.g_free(self);
        const s = std.mem.span(self);
        const slash = std.mem.lastIndexOfScalar(u8, s, '/') orelse 0;
        const path = join(&.{ s[0..slash], "/saguri" });
        if (c.g_file_test(path, 1 << 3) != 0) return path.ptr; // 実行可能か
        a.free(path);
    }
    return c.g_find_program_in_path("saguri");
}

fn ensure() void {
    if (server != null) return;
    const argv = [_]?c.Str{ exe orelse return, "serve", "--with-parent", "--socket", socket_path, null };
    server = c.g_subprocess_newv(&argv, 0, null);
    if (server) |p| c.g_subprocess_wait_async(p, null, onExit, null);
}

fn onExit(p: c.Opt, r: c.Ptr, _: c.Opt) callconv(.c) void {
    _ = c.g_subprocess_wait_finish(p.?, r, null);
    c.g_object_unref(p.?);
    server = null; // 次の要求で起動し直す
}

// ---------------------------------------------------------------------------
// 索引への追加 (巡回・フォルダ・表示中のページ)

pub const Done = *const fn (ctx: c.Opt, ok: bool, message: []const u8) void;

const Job = struct { done: Done, ctx: c.Opt, input: c.Opt };

var running: std.ArrayList(c.Ptr) = .empty;

/// saguri を実行し、終わったら出力の最後の行を渡す。
pub fn run(args: []const c.Str, input: ?[]const u8, ctx: c.Opt, done: Done) void {
    var argv: [16]?c.Str = @splat(null);
    argv[0] = exe orelse return done(ctx, false, spawn_failed);
    for (args, 1..) |x, i| argv[i] = x;
    const pipe_in: c_int = if (input != null) 1 << 0 else 0;
    // 標準出力とエラーをまとめて受け取る
    const p = c.g_subprocess_newv(&argv, pipe_in | 1 << 2 | 1 << 5, null) orelse return done(ctx, false, spawn_failed);
    const job = a.create(Job) catch @panic("メモリ不足");
    job.* = .{ .done = done, .ctx = ctx, .input = if (input) |s| c.g_bytes_new(s.ptr, s.len) else null };
    running.append(a, p) catch @panic("メモリ不足");
    c.g_subprocess_communicate_async(p, job.input, null, onDone, job);
}

fn onDone(src: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    const p = src.?;
    const job: *Job = @ptrCast(@alignCast(data.?));
    defer a.destroy(job);
    defer c.g_object_unref(p);
    for (running.items, 0..) |x, i| if (x == p) {
        _ = running.swapRemove(i);
        break;
    };
    if (job.input) |b| c.g_bytes_unref(b);
    var out: c.Opt = null;
    if (c.g_subprocess_communicate_finish(p, r, &out, null, null) == 0) return job.done(job.ctx, false, "saguri との通信に失敗しました");
    defer if (out) |b| c.g_bytes_unref(b);
    var n: usize = 0;
    const ptr = if (out) |b| c.g_bytes_get_data(b, &n) else null;
    const text = std.mem.trim(u8, if (ptr) |q| q[0..n] else "", " \n");
    const last = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |i| text[i + 1 ..] else text;
    const ok = c.g_subprocess_get_if_exited(p) != 0 and c.g_subprocess_get_successful(p) != 0;
    if (ok) return job.done(job.ctx, true, last);
    // 失敗したときは、最初に起きた問題も見せる
    const first = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    if (first.len == 0) return job.done(job.ctx, false, "saguri が途中で終了しました");
    if (first.len == last.len) return job.done(job.ctx, false, last);
    const both = join(&.{ last, " — ", first });
    defer a.free(both);
    job.done(job.ctx, false, both);
}

/// 終了時に呼ぶ。巡回中の saguri は、そこまでの分を保存してから終わる。
pub fn stopJobs() void {
    for (running.items) |p| c.g_subprocess_send_signal(p, 15);
}

// ---------------------------------------------------------------------------
// saguri:// の処理

const Fetch = struct {
    req: c.Ptr,
    head: [:0]u8,
    tries: u32 = 0,
    conn: c.Opt = null,
    sink: c.Opt = null,

    fn from(data: c.Opt) *Fetch {
        return @ptrCast(@alignCast(data.?));
    }

    fn finish(f: *Fetch) void {
        if (f.conn) |x| c.g_object_unref(x);
        if (f.sink) |x| c.g_object_unref(x);
        c.g_object_unref(f.req);
        a.free(f.head);
        a.destroy(f);
    }

    fn fail(f: *Fetch, message: c.Str) void {
        var e: ?*c.GError = null;
        c.g_set_error_literal(&e, c.g_io_error_quark(), 0, message);
        c.webkit_uri_scheme_request_finish_error(f.req, e.?);
        c.g_error_free(e.?);
        f.finish();
    }
};

pub fn onScheme(req: c.Ptr, _: c.Opt) callconv(.c) void {
    const uri = std.mem.span(c.webkit_uri_scheme_request_get_uri(req));
    const at = std.mem.indexOf(u8, uri, "://").? + 3;
    const slash = std.mem.indexOfScalarPos(u8, uri, at, '/');
    var path: []const u8 = if (slash) |i| uri[i..] else "/";
    if (std.mem.indexOfScalar(u8, path, '#')) |i| path = path[0..i];
    const f = a.create(Fetch) catch @panic("メモリ不足");
    f.* = .{ .req = c.g_object_ref(req), .head = join(&.{ "GET ", path, " HTTP/1.1\r\n\r\n" }) };
    if (std.mem.indexOfAny(u8, path, " \r\n") != null) return f.fail("アドレスが正しくありません");
    if (exe == null) return f.fail(spawn_failed);
    connectSocket(f);
}

fn connectSocket(f: *Fetch) void {
    ensure();
    const client = c.g_socket_client_new();
    const addr = c.g_unix_socket_address_new(socket_path);
    c.g_socket_client_connect_async(client, addr, null, onConnect, f);
    c.g_object_unref(addr);
    c.g_object_unref(client);
}

fn retry(data: c.Opt) callconv(.c) c_int {
    connectSocket(.from(data));
    return 0;
}

fn onConnect(src: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    const f = Fetch.from(data);
    f.conn = c.g_socket_client_connect_finish(src.?, r, null) orelse {
        // 起動直後はソケットがまだない。大きな索引の読み込みも見込んで待つ
        f.tries += 1;
        if (f.tries > 300) return f.fail("検索エンジンが応答しません");
        _ = c.g_timeout_add(if (f.tries < 20) 25 else 100, retry, f);
        return;
    };
    const out = c.g_io_stream_get_output_stream(f.conn.?);
    c.g_output_stream_write_all_async(out, f.head.ptr, f.head.len, 0, null, onSent, f);
}

fn onSent(src: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    const f = Fetch.from(data);
    if (c.g_output_stream_write_all_finish(src.?, r, null, null) == 0) return f.fail("検索エンジンとの接続が切れました");
    f.sink = c.g_memory_output_stream_new_resizable();
    // 送り手が閉じるまで読み、受け側のストリームも閉じる (CLOSE_TARGET)
    c.g_output_stream_splice_async(f.sink.?, c.g_io_stream_get_input_stream(f.conn.?), 2, 0, null, onReply, f);
}

fn onReply(src: c.Opt, r: c.Ptr, data: c.Opt) callconv(.c) void {
    const f = Fetch.from(data);
    if (c.g_output_stream_splice_finish(src.?, r, null) < 0) return f.fail("検索エンジンとの接続が切れました");
    const all = c.g_memory_output_stream_steal_as_bytes(f.sink.?);
    defer c.g_bytes_unref(all);
    var n: usize = 0;
    const ptr = c.g_bytes_get_data(all, &n) orelse return f.fail("検索エンジンの応答が空です");
    const reply = ptr[0..n];
    const end = std.mem.indexOf(u8, reply, "\r\n\r\n") orelse return f.fail("検索エンジンの応答を読めません");
    const code = std.fmt.parseInt(c_uint, if (reply.len > 12) reply[9..12] else "", 10) catch 500;
    var ctype: [96:0]u8 = @splat(0);
    const tag = "Content-Type: ";
    if (std.mem.indexOf(u8, reply[0..end], tag)) |i| {
        const from = i + tag.len;
        const to = std.mem.indexOfScalarPos(u8, reply, from, '\r').?;
        const len = @min(to - from, ctype.len);
        @memcpy(ctype[0..len], reply[from..][0..len]);
    }
    const body = reply[end + 4 ..];
    const bytes = c.g_bytes_new(body.ptr, body.len);
    const stream = c.g_memory_input_stream_new_from_bytes(bytes);
    const resp = c.webkit_uri_scheme_response_new(stream, @intCast(body.len));
    c.webkit_uri_scheme_response_set_status(resp, code, null);
    c.webkit_uri_scheme_response_set_content_type(resp, &ctype);
    c.webkit_uri_scheme_request_finish_with_response(f.req, resp);
    c.g_object_unref(resp);
    c.g_object_unref(stream);
    c.g_bytes_unref(bytes);
    f.finish();
}
