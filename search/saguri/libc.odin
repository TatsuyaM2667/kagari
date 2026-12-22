package saguri

import "core:c"

// Odin の標準ライブラリに無い、または libc 間で差が出にくい形で使いたい関数だけを宣言する。
// どれも glibc (Arch) と musl (Chimera) で同じ ABI。

@(default_calling_convention = "c")
foreign _ {
	mmap :: proc(addr: rawptr, len: c.size_t, prot, flags, fd: c.int, off: i64) -> rawptr ---
	munmap :: proc(addr: rawptr, len: c.size_t) -> c.int ---
	flock :: proc(fd: c.int, op: c.int) -> c.int ---
	@(link_name = "open")
	c_open :: proc(path: cstring, flags: c.int, #c_vararg args: ..any) -> c.int ---
	@(link_name = "close")
	c_close :: proc(fd: c.int) -> c.int ---
	lseek :: proc(fd: c.int, off: i64, whence: c.int) -> i64 ---
	unlink :: proc(path: cstring) -> c.int ---
	umask :: proc(mode: c.uint) -> c.uint ---
	prctl :: proc(op: c.int, #c_vararg args: ..any) -> c.int ---
	getppid :: proc() -> c.int ---
	signal :: proc(sig: c.int, handler: rawptr) -> rawptr ---

	socket :: proc(domain, type, protocol: c.int) -> c.int ---
	bind :: proc(fd: c.int, addr: rawptr, len: u32) -> c.int ---
	listen :: proc(fd: c.int, backlog: c.int) -> c.int ---
	accept :: proc(fd: c.int, addr: rawptr, len: ^u32) -> c.int ---
	setsockopt :: proc(fd, level, name: c.int, val: rawptr, len: u32) -> c.int ---
	recv :: proc(fd: c.int, buf: rawptr, len: c.size_t, flags: c.int) -> c.ssize_t ---
	send :: proc(fd: c.int, buf: rawptr, len: c.size_t, flags: c.int) -> c.ssize_t ---

	iconv_open :: proc(to, from: cstring) -> rawptr ---
	iconv :: proc(cd: rawptr, inbuf: ^[^]u8, inleft: ^c.size_t, outbuf: ^[^]u8, outleft: ^c.size_t) -> c.size_t ---
	iconv_close :: proc(cd: rawptr) -> c.int ---
}

O_RDONLY :: 0
O_RDWR :: 2
O_CREAT :: 0o100
O_CLOEXEC :: 0o2000000
LOCK_EX :: 2
PROT_READ :: 1
MAP_PRIVATE :: 2
MAP_FAILED :: ~uintptr(0)
AF_UNIX :: 1
AF_INET :: 2
AF_INET6 :: 10
SOCK_STREAM :: 1
SOCK_CLOEXEC :: 0o2000000
SOL_SOCKET :: 1
SO_REUSEADDR :: 2
SO_RCVTIMEO :: 20
SO_SNDTIMEO :: 21
MSG_NOSIGNAL :: 0x4000
PR_SET_PDEATHSIG :: 1
SIGINT :: 2
SIGPIPE :: 13
SIGTERM :: 15
