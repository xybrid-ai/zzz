//! A probe's connection as the dashboard keeps it: what has arrived but is
//! not a whole frame yet, and when a lost one is tried again.
//!
//! The session's own probe (`Connection`) and every other one (`peer.Peer`)
//! connect, read and back off through the same `Link`. What a frame means to
//! either, and what losing the connection does to a run, is theirs.
//!
//! Everything here runs on the event loop's thread. Over SSH a thread of
//! `ssh_transport` holds the other end of the socket, never this one.

const std = @import("std");
const net = @import("net_compat");
const proto = @import("proto");
const time_compat = @import("time_compat");

const wire = @import("../wire.zig");

/// The part of a connection that is the same for every probe. It owns no
/// descriptor: the socket and the Hello stay with the device, which hands
/// them in.
pub const Link = struct {
    /// Sized for the largest frame the probe can interleave on the
    /// wire. Magic-dispatch picks the size once the first 4 bytes land
    /// — and for TokenText, once its header has.
    read_buf: [proto.max_frame_bytes]u8 align(@alignOf(proto.TelemetryFrame)) = undefined,
    read_pos: usize = 0,
    /// When anything last arrived on the connection: the measure of a
    /// session gone quiet (`wire.silentTooLong`).
    last_heard_ns: i128 = 0,
    next_retry_at_ns: i128 = 0,
    /// The wait after the next failure. It doubles each time, up to
    /// `wire.reconnect_max_ms`.
    backoff_ms: i64 = wire.reconnect_min_ms,

    /// Connect to `endpoint`, read its Hello into `hello_buf` and ask for its
    /// hardware. The caller owns the socket and gives it back to `drop`. On
    /// failure `hello_buf` may hold part of a Hello.
    pub fn open(
        self: *Link,
        endpoint: []const u8,
        hello_buf: *align(@alignOf(proto.Hello)) [@sizeOf(proto.Hello)]u8,
    ) !std.posix.fd_t {
        const fd = try wire.connectAndReadHello(endpoint, hello_buf);
        wire.requestHardwareInfo(fd) catch {};
        // After the connect, which over SSH can take seconds.
        self.last_heard_ns = time_compat.nanoTimestamp();
        self.backoff_ms = wire.reconnect_min_ms;
        self.read_pos = 0;
        return fd;
    }

    /// `open`, unless the last failure was too short a while ago. Null then,
    /// and when it fails, which puts the next attempt off.
    pub fn reopen(
        self: *Link,
        endpoint: []const u8,
        hello_buf: *align(@alignOf(proto.Hello)) [@sizeOf(proto.Hello)]u8,
    ) ?std.posix.fd_t {
        const now_ns = time_compat.nanoTimestamp();
        if (now_ns < self.next_retry_at_ns) return null;
        return self.open(endpoint, hello_buf) catch {
            self.backOff(now_ns);
            return null;
        };
    }

    /// Close `sock_opt`, forget what was read of an unfinished frame, and arm
    /// the next attempt. Idempotent on `sock_opt` already being null.
    pub fn drop(self: *Link, sock_opt: *?std.posix.fd_t) void {
        if (sock_opt.*) |fd| net.close(fd);
        sock_opt.* = null;
        self.read_pos = 0;
        self.backOff(time_compat.nanoTimestamp());
    }

    /// Let the next attempt be made at once, as if none had failed.
    pub fn retryNow(self: *Link) void {
        self.next_retry_at_ns = 0;
        self.backoff_ms = wire.reconnect_min_ms;
    }

    fn backOff(self: *Link, now_ns: i128) void {
        self.next_retry_at_ns = now_ns + @as(i128, self.backoff_ms) * std.time.ns_per_ms;
        self.backoff_ms = @min(self.backoff_ms * 2, wire.reconnect_max_ms);
    }

    /// Service the socket after `poll` returned `revents` for it: at most one
    /// read, then every whole frame the buffer holds. Returns true when a
    /// redraw is warranted.
    ///
    /// `device` is whoever the connection belongs to. `applyFrame` folds one
    /// frame into it and says whether that shows; `scheduleReconnect` is
    /// called when the connection is lost, and must `drop` it.
    pub fn pump(self: *Link, fd: std.posix.fd_t, revents: i16, device: anytype) bool {
        if (revents & wire.sock_err_mask != 0) {
            device.scheduleReconnect();
            return true;
        }
        if (revents & std.posix.POLL.IN == 0) return false;

        const n = std.posix.read(fd, self.read_buf[self.read_pos..]) catch |e| switch (e) {
            // Sockets stay non-blocking after connect; if poll signalled
            // IN but the data drained between poll and read (rare, but
            // possible across signals), skip this iteration rather than
            // treating it as a disconnect.
            error.WouldBlock => return false,
            else => {
                device.scheduleReconnect();
                return true;
            },
        };
        if (n == 0) {
            device.scheduleReconnect();
            return true;
        }
        self.read_pos += n;
        self.last_heard_ns = time_compat.nanoTimestamp();

        // The probe interleaves TelemetryFrame (128 B) and EngineReport
        // (64 B) on one stream; the magic at buf[0..4] says which is next.
        var dirty = false;
        while (true) {
            const frame = wire.extractFrame(&self.read_buf, &self.read_pos);
            switch (frame) {
                .none => return dirty,
                // Wire desync — the probe's protocol is broken, or we're
                // talking to something else entirely. Reconnecting re-reads
                // Hello and resyncs (or fails with a clear error).
                .desync => {
                    device.scheduleReconnect();
                    return true;
                },
                else => dirty = device.applyFrame(frame) or dirty,
            }
        }
    }
};

/// The connection to the primary: the first device of the session, whose
/// Hello the dashboard is titled by.
///
/// It must not move once `connect` has been called. The session's
/// `engine.model` and everything else read out of `hello()` point into
/// `hello_buf`, and stay valid until the next Hello or `deinit`.
pub const Connection = struct {
    /// Borrowed: from the command line, or from the device set it is in.
    endpoint: []const u8,
    /// Owned. Null while there is no connection.
    sock_opt: ?std.posix.fd_t = null,
    /// An empty Hello until a probe sends one, never `undefined`: the
    /// dashboard reads the names in here on every frame, and a session
    /// installed by `c` is drawn before its primary has connected — or
    /// if it never does. Undefined, that frame showed whatever the
    /// previous session left in this memory, under the new device.
    hello_buf: [@sizeOf(proto.Hello)]u8 align(@alignOf(proto.Hello)) = std.mem.toBytes(proto.Hello{}),
    link: Link = .{},

    pub fn deinit(self: *Connection) void {
        if (self.sock_opt) |fd| net.close(fd);
        self.sock_opt = null;
    }

    pub fn hello(self: *const Connection) *const proto.Hello {
        return @ptrCast(@alignCast(&self.hello_buf));
    }

    /// Take a Hello the probe sent again on an open connection.
    pub fn replaceHello(self: *Connection, latest: *const proto.Hello) void {
        self.hello_buf = std.mem.toBytes(latest.*);
    }

    pub fn connect(self: *Connection) !void {
        self.sock_opt = try self.link.open(self.endpoint, &self.hello_buf);
    }

    /// Connect again if the connection is lost and the backoff window has
    /// elapsed. Returns true when it did.
    pub fn tryReconnect(self: *Connection) bool {
        if (self.sock_opt != null) return false;
        self.sock_opt = self.link.reopen(self.endpoint, &self.hello_buf) orelse return false;
        return true;
    }

    pub fn drop(self: *Connection) void {
        self.link.drop(&self.sock_opt);
    }
};

/// Whoever a link belongs to, with what the link told it.
const TestDevice = struct {
    link: Link = .{},
    sock_opt: ?std.posix.fd_t = null,
    reports: [8]proto.EngineReport = undefined,
    len: usize = 0,
    /// What `applyFrame` answers.
    shows: bool = true,

    /// Connects `sock_opt` to the returned end, which the caller closes.
    fn attach(self: *TestDevice) !std.posix.fd_t {
        var fds: [2]std.posix.fd_t = undefined;
        if (std.c.socketpair(@intCast(std.posix.AF.UNIX), @intCast(std.posix.SOCK.STREAM), 0, &fds) != 0) return error.SocketPairFailed;
        errdefer for (fds) |fd| net.close(fd);
        try net.setNonBlocking(fds[0]);
        self.sock_opt = fds[0];
        return fds[1];
    }

    pub fn applyFrame(self: *TestDevice, frame: wire.Frame) bool {
        self.reports[self.len] = frame.engine_report;
        self.len += 1;
        return self.shows;
    }

    pub fn scheduleReconnect(self: *TestDevice) void {
        self.link.drop(&self.sock_opt);
    }

    fn pump(self: *TestDevice, revents: i16) bool {
        return self.link.pump(self.sock_opt.?, revents, self);
    }
};

const test_report: proto.EngineReport = .{ .phase = 1, .ts_ns = 1, .token_index = 1, .tokens_total = 64, .decode_tok_s = 30, .prefill_tok_s = 120 };

test "a link hands over each frame once it is whole, however the reads split it" {
    const poll = std.posix.POLL;
    var device: TestDevice = .{};
    defer if (device.sock_opt) |fd| net.close(fd);
    const probe = try device.attach();
    defer net.close(probe);
    const bytes = std.mem.asBytes(&test_report);

    try std.testing.expect(!device.pump(0));
    // Told there is something to read when there is not.
    try std.testing.expect(!device.pump(poll.IN));
    try std.testing.expectEqual(@as(i128, 0), device.link.last_heard_ns);

    for (bytes, 1..) |*byte, sent| {
        try std.testing.expectEqual(@as(usize, 1), try net.write(probe, byte[0..1]));
        try std.testing.expectEqual(sent == bytes.len, device.pump(poll.IN));
        try std.testing.expectEqual(sent % bytes.len, device.link.read_pos);
    }
    try std.testing.expect(device.link.last_heard_ns > 0);

    // Two whole frames and half of a third arrive in one read. Neither of the
    // two shows, so there is nothing to redraw for.
    device.shows = false;
    const burst = bytes.* ++ bytes.* ++ bytes[0 .. bytes.len / 2].*;
    try std.testing.expectEqual(burst.len, try net.write(probe, &burst));
    try std.testing.expect(!device.pump(poll.IN));
    try std.testing.expectEqual(bytes.len / 2, device.link.read_pos);

    try std.testing.expectEqual(@as(usize, 3), device.len);
    for (device.reports[0..device.len]) |report| try std.testing.expectEqualSlices(u8, bytes, std.mem.asBytes(&report));
}

test "a link is lost to a socket error, the end of the stream and a frame nobody defined" {
    const poll = std.posix.POLL;
    for ([_]struct { sent: []const u8, revents: i16 }{
        .{ .sent = "", .revents = poll.ERR },
        .{ .sent = "", .revents = poll.IN | poll.HUP },
        .{ .sent = "", .revents = poll.NVAL },
        .{ .sent = "", .revents = poll.IN },
        .{ .sent = "junk", .revents = poll.IN },
    }) |case| {
        var device: TestDevice = .{};
        defer if (device.sock_opt) |fd| net.close(fd);
        const probe = try device.attach();
        // Part of a frame is held back when the connection goes.
        device.link.read_pos = if (case.sent.len > 0) 0 else 8;
        device.link.read_buf[0..8].* = std.mem.asBytes(&test_report)[0..8].*;
        try std.testing.expectEqual(case.sent.len, try net.write(probe, case.sent));
        net.close(probe);

        try std.testing.expect(device.pump(case.revents));
        try std.testing.expectEqual(null, device.sock_opt);
        try std.testing.expectEqual(@as(usize, 0), device.link.read_pos);
        try std.testing.expect(device.link.next_retry_at_ns > time_compat.nanoTimestamp());
        try std.testing.expectEqual(@as(usize, 0), device.len);
    }
}

test "a lost link waits twice as long after each failure, up to the limit" {
    var hello_buf: [@sizeOf(proto.Hello)]u8 align(@alignOf(proto.Hello)) = undefined;
    const nowhere = "/no-such-zzzbench-test-path/probe.sock";
    var link: Link = .{};
    var none: ?std.posix.fd_t = null;
    for ([_]i64{ 250, 500, 1000, 2000, 4000, 4000 }) |wait_ms| {
        const before_ns = time_compat.nanoTimestamp();
        // However it failed: a lost connection, or an attempt to make one.
        if (wait_ms == 250) link.drop(&none) else try std.testing.expectEqual(null, link.reopen(nowhere, &hello_buf));
        const after_ns = time_compat.nanoTimestamp();
        const wait_ns = wait_ms * std.time.ns_per_ms;
        try std.testing.expect(link.next_retry_at_ns >= before_ns + wait_ns and link.next_retry_at_ns <= after_ns + wait_ns);

        // Too early: no attempt, so no longer wait either.
        const backoff_ms = link.backoff_ms;
        try std.testing.expectEqual(null, link.reopen(nowhere, &hello_buf));
        try std.testing.expectEqual(backoff_ms, link.backoff_ms);
        link.next_retry_at_ns = 0;
    }
    link.next_retry_at_ns = std.math.maxInt(i128);
    link.retryNow();
    try std.testing.expectEqual(null, link.reopen(nowhere, &hello_buf));
    try std.testing.expectEqual(2 * wire.reconnect_min_ms, link.backoff_ms);
}

/// A probe that takes one connection, sends `greeting` and reads what the
/// bench says to that until it hangs up.
const TestProbe = struct {
    listener: net.fd_t,
    greeting: []const u8,
    received: [2 * @sizeOf(proto.HardwareInfoRequest)]u8 = undefined,
    received_len: usize = 0,
    failure: ?anyerror = null,

    fn work(self: *TestProbe) void {
        self.serve() catch |err| {
            self.failure = err;
        };
    }

    fn serve(self: *TestProbe) !void {
        var pending = [_]std.posix.pollfd{.{ .fd = self.listener, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&pending, 10_000) == 0) return error.NobodyConnected;
        const fd = try net.accept(self.listener, null, null, 0);
        defer net.close(fd);
        if (try net.write(fd, self.greeting) != self.greeting.len) return error.ShortWrite;
        while (self.received_len < self.received.len) {
            const n = try std.posix.read(fd, self.received[self.received_len..]);
            if (n == 0) return;
            self.received_len += n;
        }
    }
};

test "a connection reads a Hello, asks for the hardware once, and is empty without one" {
    var hello: proto.Hello = .{ .has_engine = 1 };
    @memcpy(hello.device_name[0.."test-device".len], "test-device");
    var foreign = hello;
    foreign.magic ^= 1;
    for ([_]struct { sent: *const proto.Hello, failure: ?anyerror }{
        .{ .sent = &hello, .failure = null },
        .{ .sent = &foreign, .failure = error.BadHelloMagic },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        // Relative: a socket's path has little room.
        var path_buf: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/probe.sock", .{tmp.sub_path});
        const address: net.Address = try .initUnix(path);
        const listener = try net.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
        defer net.close(listener);
        try net.bind(listener, address.ptr(), address.len());
        try net.listen(listener, 1);

        var probe: TestProbe = .{ .listener = listener, .greeting = std.mem.asBytes(case.sent) };
        const thread = try std.Thread.spawn(.{}, TestProbe.work, .{&probe});
        var connection: Connection = .{ .endpoint = path };
        connection.link.read_pos = 8;
        connection.link.backoff_ms = wire.reconnect_max_ms;
        const failure: ?anyerror = if (connection.connect()) |_| null else |err| err;
        const connected = connection.sock_opt != null;
        connection.deinit();
        thread.join();

        try std.testing.expectEqual(null, probe.failure);
        try std.testing.expectEqual(case.failure, failure);
        try std.testing.expectEqual(case.failure == null, connected);
        try std.testing.expectEqual(null, connection.sock_opt);
        if (case.failure != null) {
            try std.testing.expectEqual(@as(usize, 0), probe.received_len);
            continue;
        }
        const request: proto.HardwareInfoRequest = .{};
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&request), probe.received[0..probe.received_len]);
        try std.testing.expectEqualStrings("test-device", proto.Hello.nameSlice(&connection.hello().device_name));
        try std.testing.expectEqual(@as(usize, 0), connection.link.read_pos);
        try std.testing.expectEqual(wire.reconnect_min_ms, connection.link.backoff_ms);
    }
}
