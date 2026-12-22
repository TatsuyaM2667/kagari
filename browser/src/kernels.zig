//! asm/kernels_x86_64.S の束縛と、x86-64 以外で使う移植版。
const builtin = @import("builtin");

const native = builtin.cpu.arch == .x86_64;

extern fn kgr_lower(dst: [*]u8, src: [*]const u8, n: usize) void;
extern fn kgr_find(hay: [*]const u8, hay_len: usize, needle: [*]const u8, needle_len: usize) isize;

pub fn lower(dst: []u8, src: []const u8) void {
    if (dst.len < src.len) unreachable;
    if (native) return kgr_lower(dst.ptr, src.ptr, src.len);
    for (src, 0..) |b, i| dst[i] = if (b >= 'A' and b <= 'Z') b + 32 else b;
}

pub fn find(hay: []const u8, needle: []const u8) ?usize {
    if (native) {
        const at = kgr_find(hay.ptr, hay.len, needle.ptr, needle.len);
        return if (at < 0) null else @intCast(at);
    }
    if (needle.len > hay.len) return null;
    var i: usize = 0;
    outer: while (i + needle.len <= hay.len) : (i += 1) {
        for (needle, 0..) |b, j| if (hay[i + j] != b) continue :outer;
        return i;
    }
    return null;
}
