//! Socket operations used by zzzprobe and zzzbench.
//!
//! The tools run a single-client `poll()` loop of their own, on descriptors.
//! Zig 0.16 has its networking behind an `Io`, in `std.Io.net`, and
//! `std.posix` has no `socket`, `bind`, `listen`, `accept`, `connect`,
//! `getsockopt`, `fcntl`, `write` or `close`. They are here: raw system calls
//! on Linux and Android, where zzzprobe often runs without libc, and libc on
//! Darwin. `setsockopt`, `poll` and `read` are called in `std.posix`.

const std = @import("std");
const builtin = @import("builtin");

const linux = std.os.linux;
const is_linux = builtin.os.tag == .linux;

pub const fd_t = std.posix.fd_t;
pub const socklen_t = std.posix.socklen_t;
pub const sockaddr = std.posix.sockaddr;

/// Errors surfaced to the tools. The set is intentionally narrow: the
/// `poll()`-driven call sites only branch on `WouldBlock`, `BrokenPipe`,
/// and `ConnectionResetByPeer`; everything else is a fail-fast setup
/// error that aborts the connection attempt.
pub const Error = error{
    WouldBlock,
    BrokenPipe,
    ConnectionResetByPeer,
    ConnectionRefused,
    /// Bind target already in use — typically a probe is already running
    /// on this port/path. The common operator error; surfaced distinctly
    /// so the message says what to do (kill the other probe) instead of
    /// the opaque catch-all.
    AddressInUse,
    AddressNotAvailable,
    PermissionDenied,
    SocketError,
};

/// Decode a raw Linux syscall return into the kept-narrow `Error` set,
/// or `null` on success. `std.os.linux.errno` maps the `[-4095, -1]`
/// return range to an `E` enum (`.SUCCESS` otherwise).
fn linuxErr(rc: usize) ?Error {
    return switch (linux.errno(rc)) {
        .SUCCESS => null,
        .AGAIN => Error.WouldBlock,
        .INPROGRESS => Error.WouldBlock,
        .PIPE => Error.BrokenPipe,
        .CONNRESET => Error.ConnectionResetByPeer,
        .CONNREFUSED => Error.ConnectionRefused,
        .ADDRINUSE => Error.AddressInUse,
        .ADDRNOTAVAIL => Error.AddressNotAvailable,
        .ACCES => Error.PermissionDenied,
        else => Error.SocketError,
    };
}

/// Decode a libc return (`-1` sentinel + thread-local errno) into the
/// kept-narrow `Error` set, or `null` on success.
fn libcErr(rc: anytype) ?Error {
    return switch (std.posix.errno(rc)) {
        .SUCCESS => null,
        .AGAIN => Error.WouldBlock,
        .INPROGRESS => Error.WouldBlock,
        .PIPE => Error.BrokenPipe,
        .CONNRESET => Error.ConnectionResetByPeer,
        .CONNREFUSED => Error.ConnectionRefused,
        .ADDRINUSE => Error.AddressInUse,
        .ADDRNOTAVAIL => Error.AddressNotAvailable,
        .ACCES => Error.PermissionDenied,
        else => Error.SocketError,
    };
}

/// A new socket, close-on-exec whether or not `socket_type` asks for it: a
/// connection has to end when its owner closes it, and a probe or an adb
/// server started meanwhile can outlive the bench. `socket_type` accepts
/// `std.posix.SOCK.NONBLOCK`.
///
/// Darwin sets both in a call of their own, so a child that another thread
/// starts in between still inherits the socket.
pub fn socket(domain: u32, socket_type: u32, protocol: u32) Error!fd_t {
    if (is_linux) {
        // Linux accepts SOCK_NONBLOCK / SOCK_CLOEXEC OR'd into the type
        // argument directly.
        const rc = linux.socket(domain, socket_type | std.posix.SOCK.CLOEXEC, protocol);
        if (linuxErr(rc)) |e| return e;
        return @intCast(rc);
    }
    // Darwin's socket(2) rejects the Linux-only SOCK_NONBLOCK /
    // SOCK_CLOEXEC type bits (EINVAL). Strip them, create the socket,
    // then apply both via fcntl.
    const nonblock_requested = socket_type & std.posix.SOCK.NONBLOCK != 0;
    const filtered = socket_type & ~@as(u32, std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC);
    const rc = std.c.socket(@intCast(domain), @intCast(filtered), @intCast(protocol));
    if (libcErr(rc)) |e| return e;
    const fd: fd_t = rc;
    errdefer close(fd);
    try setCloseOnExec(fd);
    if (nonblock_requested) try setNonBlocking(fd);
    return fd;
}

pub fn bind(fd: fd_t, addr: *const sockaddr, len: socklen_t) Error!void {
    if (is_linux) {
        if (linuxErr(linux.bind(fd, addr, len))) |e| return e;
        return;
    }
    if (libcErr(std.c.bind(fd, addr, len))) |e| return e;
}

pub fn listen(fd: fd_t, backlog: u31) Error!void {
    if (is_linux) {
        if (linuxErr(linux.listen(fd, backlog))) |e| return e;
        return;
    }
    if (libcErr(std.c.listen(fd, backlog))) |e| return e;
}

/// Accept a connection, close-on-exec as `socket` makes one. `flags` accepts
/// `std.posix.SOCK.NONBLOCK`. On Linux both map to `accept4`'s flags
/// argument; on Darwin (no `accept4`) they are applied with a follow-up
/// `fcntl` so callers get identical semantics on both platforms.
pub fn accept(
    fd: fd_t,
    addr: ?*sockaddr,
    addr_len: ?*socklen_t,
    flags: u32,
) Error!fd_t {
    if (is_linux) {
        const rc = linux.accept4(fd, addr, addr_len, flags | std.posix.SOCK.CLOEXEC);
        if (linuxErr(rc)) |e| return e;
        return @intCast(rc);
    }
    const rc = std.c.accept(fd, addr, addr_len);
    if (libcErr(rc)) |e| return e;
    const client: fd_t = rc;
    errdefer close(client);
    try setCloseOnExec(client);
    if (flags & std.posix.SOCK.NONBLOCK != 0) try setNonBlocking(client);
    return client;
}

pub fn connect(fd: fd_t, addr: *const sockaddr, len: socklen_t) Error!void {
    if (is_linux) {
        if (linuxErr(linux.connect(fd, addr, len))) |e| return e;
        return;
    }
    if (libcErr(std.c.connect(fd, addr, len))) |e| return e;
}

pub fn getsockopt(fd: fd_t, level: i32, optname: u32, opt: []u8) Error!void {
    var len: socklen_t = @intCast(opt.len);
    if (is_linux) {
        if (linuxErr(linux.getsockopt(fd, level, optname, opt.ptr, &len))) |e| return e;
        return;
    }
    if (libcErr(std.c.getsockopt(fd, level, optname, opt.ptr, &len))) |e| return e;
}

/// Write as much of `bytes` as `fd` takes, and return how much that was.
///
/// An interrupted write is retried, up to `retries_max` times: the dashboard
/// is drawn through here, and a SIGWINCH meanwhile must not end it.
pub fn write(fd: fd_t, bytes: []const u8) Error!usize {
    var retries: u32 = 0;
    const retries_max: u32 = 256;
    while (true) {
        if (is_linux) {
            const rc = linux.write(fd, bytes.ptr, bytes.len);
            if (linux.errno(rc) == .INTR) {
                retries += 1;
                if (retries >= retries_max) return Error.SocketError;
                continue;
            }
            if (linuxErr(rc)) |e| return e;
            return @intCast(rc);
        } else {
            const rc = std.c.write(fd, bytes.ptr, bytes.len);
            if (std.posix.errno(rc) == .INTR) {
                retries += 1;
                if (retries >= retries_max) return Error.SocketError;
                continue;
            }
            if (libcErr(rc)) |e| return e;
            return @intCast(rc);
        }
    }
}

pub fn close(fd: fd_t) void {
    if (is_linux) {
        _ = linux.close(fd);
        return;
    }
    _ = std.c.close(fd);
}

/// What `SOCK_CLOEXEC` does on Linux, for Darwin, which has no such flag.
fn setCloseOnExec(fd: fd_t) Error!void {
    if (libcErr(std.c.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)))) |e| return e;
}

/// Set `O_NONBLOCK` on `fd` via `fcntl`. Used by the engine-stdout pipe
/// in zzzprobe and the Darwin paths above.
pub fn setNonBlocking(fd: fd_t) Error!void {
    const nonblock_bit: usize = 1 << @bitOffsetOf(std.posix.O, "NONBLOCK");
    if (is_linux) {
        const flags = linux.fcntl(fd, std.posix.F.GETFL, 0);
        if (linuxErr(flags)) |e| return e;
        if (linuxErr(linux.fcntl(fd, std.posix.F.SETFL, flags | nonblock_bit))) |e| return e;
        return;
    }
    const flags = std.c.fcntl(fd, std.posix.F.GETFL);
    if (libcErr(flags)) |e| return e;
    const flags_u: usize = @intCast(flags);
    if (libcErr(std.c.fcntl(fd, std.posix.F.SETFL, flags_u | nonblock_bit))) |e| return e;
}

/// An address of the two families the tools use: IPv4 (TCP) and Unix-domain
/// (path or abstract). Holds the platform `sockaddr` inline, so what `ptr()`
/// returns is valid for as long as the address stays where it is.
pub const Address = union(enum) {
    in: sockaddr.in,
    un: struct { sa: sockaddr.un, len: socklen_t },

    pub fn initIp4(addr_bytes: [4]u8, port: u16) Address {
        return .{
            .in = .{
                // Port is network byte order; the 4 address bytes are
                // already network order, so reinterpret them as a u32
                // without swapping.
                .port = std.mem.nativeToBig(u16, port),
                .addr = @bitCast(addr_bytes),
            },
        };
    }

    /// The address `text` writes out, or null when it is not four numbers
    /// and so has to be looked up.
    pub fn parseIp4(text: []const u8, port: u16) ?Address {
        return initIp4(parseIp4Bytes(text) orelse return null, port);
    }

    /// Build an IPv4 TCP address from either a dotted-quad literal or,
    /// on Darwin hosts, a DNS/mDNS hostname. zzzbench uses this for
    /// non-Android device probes such as `tcp:iphone.local:7779`. A
    /// name is looked up on the calling thread, without a limit: the
    /// bench asks through `host_lookup.zig`, which has one.
    pub fn initIp4Host(host: []const u8, port: u16) Error!Address {
        if (parseIp4(host, port)) |known| return known;

        // Linux/Android zzzprobe never needs outbound hostname connects.
        // Keep that path libc-free; Darwin zzzbench already depends on
        // libc for sockets and terminal sizing.
        if (is_linux) return Error.SocketError;

        var host_buf: [256]u8 = undefined;
        if (host.len == 0 or host.len >= host_buf.len) return Error.SocketError;
        @memcpy(host_buf[0..host.len], host);
        host_buf[host.len] = 0;
        const host_z: [*:0]const u8 = @ptrCast(&host_buf);

        var service_buf: [16]u8 = undefined;
        const service_z = std.fmt.bufPrintZ(&service_buf, "{d}", .{port}) catch return Error.SocketError;

        var hints = std.mem.zeroes(std.c.addrinfo);
        hints.family = @intCast(std.posix.AF.INET);
        hints.socktype = @intCast(std.posix.SOCK.STREAM);

        var resolved: ?*std.c.addrinfo = null;
        const rc = std.c.getaddrinfo(host_z, service_z.ptr, &hints, &resolved);
        if (@intFromEnum(rc) != 0) return Error.SocketError;
        const head = resolved orelse return Error.SocketError;
        defer std.c.freeaddrinfo(head);

        var it: ?*std.c.addrinfo = head;
        while (it) |ai| : (it = ai.next) {
            if (ai.family != std.posix.AF.INET) continue;
            const raw = ai.addr orelse continue;
            const sin: *const sockaddr.in = @ptrCast(@alignCast(raw));
            return .{ .in = sin.* };
        }
        return Error.SocketError;
    }

    /// Build a Unix-domain address. A leading '@' selects the Linux
    /// abstract namespace (first path byte is NUL, name follows). The
    /// returned `len` covers only the bytes actually used so the kernel
    /// doesn't read past the name.
    pub fn initUnix(path: []const u8) Error!Address {
        var sa = sockaddr.un{ .family = std.posix.AF.UNIX, .path = undefined };
        if (path.len >= sa.path.len) return Error.SocketError;
        @memset(&sa.path, 0);
        if (path.len > 0 and path[0] == '@') {
            // Abstract socket: leading NUL, then the name (sans '@').
            sa.path[0] = 0;
            @memcpy(sa.path[1 .. 1 + (path.len - 1)], path[1..]);
        } else {
            @memcpy(sa.path[0..path.len], path);
        }
        // Address length = sun_family offset + bytes of sun_path in use.
        // Abstract sockets use exactly `path.len` bytes (leading NUL +
        // the `path.len - 1` name chars) and must NOT include a trailing
        // NUL — appending one makes the name `\x00foo\x00`, which won't
        // match a peer bound to `\x00foo`. Filesystem sockets include
        // the NUL terminator, so `path.len + 1`.
        const is_abstract = path.len > 0 and path[0] == '@';
        const path_used: socklen_t = @intCast(if (is_abstract) path.len else path.len + 1);
        const family_len: socklen_t = @intCast(@offsetOf(sockaddr.un, "path"));
        return .{ .un = .{ .sa = sa, .len = family_len + path_used } };
    }

    pub fn ptr(self: *const Address) *const sockaddr {
        return switch (self.*) {
            .in => |*a| @ptrCast(a),
            .un => |*a| @ptrCast(&a.sa),
        };
    }

    pub fn len(self: *const Address) socklen_t {
        return switch (self.*) {
            .in => @sizeOf(sockaddr.in),
            .un => |a| a.len,
        };
    }
};

fn parseIp4Bytes(text: []const u8) ?[4]u8 {
    var parts: [4]u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, text, '.');
    while (it.next()) |part| {
        if (count >= parts.len or part.len == 0) return null;
        parts[count] = std.fmt.parseInt(u8, part, 10) catch return null;
        count += 1;
    }
    if (count != parts.len) return null;
    return parts;
}

test "no child inherits a socket made or accepted here, whatever flags were asked for" {
    const testing = std.testing;
    const SOCK = std.posix.SOCK;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Relative, so that it fits a socket address wherever the checkout is.
    var path_buf: [64]u8 = undefined;
    const address: Address = try .initUnix(try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/test.sock", .{tmp.sub_path}));
    const listener = try socket(std.posix.AF.UNIX, SOCK.STREAM, 0);
    defer close(listener);
    try bind(listener, address.ptr(), address.len());
    try listen(listener, 1);
    try expectFlags(listener, .{ .nonblocking = false });

    for ([_]u32{ 0, SOCK.CLOEXEC, SOCK.NONBLOCK, SOCK.NONBLOCK | SOCK.CLOEXEC }) |flags| {
        const client = try socket(std.posix.AF.UNIX, SOCK.STREAM | flags, 0);
        defer close(client);
        try connect(client, address.ptr(), address.len());
        const accepted = try accept(listener, null, null, flags);
        defer close(accepted);
        for ([_]fd_t{ client, accepted }) |fd| try expectFlags(fd, .{ .nonblocking = flags & SOCK.NONBLOCK != 0 });
    }
}

fn expectFlags(fd: fd_t, expected: struct { nonblocking: bool }) !void {
    const F = std.posix.F;
    const descriptor = if (is_linux) linux.fcntl(fd, F.GETFD, 0) else std.c.fcntl(fd, F.GETFD);
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(descriptor));
    try std.testing.expect(descriptor & std.posix.FD_CLOEXEC != 0);
    const status = if (is_linux) linux.fcntl(fd, F.GETFL, 0) else std.c.fcntl(fd, F.GETFL);
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(status));
    const nonblock_bit = 1 << @bitOffsetOf(std.posix.O, "NONBLOCK");
    try std.testing.expectEqual(expected.nonblocking, status & nonblock_bit != 0);
}
