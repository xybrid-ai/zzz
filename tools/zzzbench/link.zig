//! The bench's end of a probe connection that has to last: what has arrived
//! but is not a whole frame yet, and when a lost one is tried again.
//!
//! The session's own probe (`session/connection.zig`) and every other one
//! (`peer.zig`) connect, read and back off through the same `Link`. What a
//! frame means to either, and what losing the connection does to a run, is
//! theirs.
//!
//! Everything here runs on the event loop's thread. Over SSH a thread of
//! `ssh_transport` holds the other end of the socket, never this one.

const std = @import("std");
const net = @import("net_compat");
const proto = @import("proto");
const time_compat = @import("time_compat");

const host_lookup = @import("host_lookup.zig");
const stand_in = @import("stand_in.zig");
const wire = @import("wire.zig");

/// The part of a connection that is the same for every probe. It owns no
/// descriptor: the socket and the Hello stay with the device, which hands
/// them in. What it does own is a lookup of the device's host name, so it is
/// for one endpoint.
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
    lookup: host_lookup.Lookup = .{},

    pub fn deinit(self: *Link) void {
        self.lookup.deinit();
    }

    /// Connect to `endpoint`, read its Hello into `hello_buf` and ask for its
    /// hardware. The caller owns the socket and gives it back to `drop`. On
    /// failure `hello_buf` is as it was: the last Hello stays on screen, and
    /// slices of it stay in use, until another has arrived whole. A host name
    /// is waited for, up to `host_lookup.patience_ms`: this is for a command,
    /// or a device the operator has just chosen.
    pub fn open(
        self: *Link,
        endpoint: []const u8,
        hello_buf: *align(@alignOf(proto.Hello)) [@sizeOf(proto.Hello)]u8,
    ) !std.posix.fd_t {
        return self.openWithin(endpoint, hello_buf, host_lookup.patience_ms);
    }

    fn openWithin(
        self: *Link,
        endpoint: []const u8,
        hello_buf: *align(@alignOf(proto.Hello)) [@sizeOf(proto.Hello)]u8,
        lookup_wait_ms: u32,
    ) !std.posix.fd_t {
        var latest: [@sizeOf(proto.Hello)]u8 align(@alignOf(proto.Hello)) = undefined;
        const fd = try wire.connectAndReadHelloWithin(endpoint, &latest, &self.lookup, lookup_wait_ms);
        hello_buf.* = latest;
        // A connection lost already shows at the next read.
        wire.requestHardwareInfo(fd) catch {};
        // After the connect, which over SSH can take seconds.
        self.last_heard_ns = time_compat.nanoTimestamp();
        self.backoff_ms = wire.reconnect_min_ms;
        self.read_pos = 0;
        return fd;
    }

    /// `open`, unless the last failure was too short a while ago. Null then,
    /// and when it fails, which puts the next attempt off. Null too while the
    /// host name is being looked up, which it never waits for: the attempt has
    /// not failed, and the next turn of the event loop goes on with it.
    pub fn reopen(
        self: *Link,
        endpoint: []const u8,
        hello_buf: *align(@alignOf(proto.Hello)) [@sizeOf(proto.Hello)]u8,
    ) ?std.posix.fd_t {
        const now_ns = time_compat.nanoTimestamp();
        if (now_ns < self.next_retry_at_ns) return null;
        return self.openWithin(endpoint, hello_buf, 0) catch |err| {
            if (err != error.LookupUnanswered) self.backOff(now_ns);
            return null;
        };
    }

    /// Close `sock_opt`, forget what was read of an unfinished frame, and put
    /// the next attempt off. Without a connection to close that still counts
    /// as a failure, and lengthens the wait.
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
        // A probe that has left may have sent its last frames first: those are
        // read before the connection counts as lost.
        if (revents & std.posix.POLL.IN == 0) {
            if (revents & wire.sock_err_mask == 0) return false;
            device.scheduleReconnect();
            return true;
        }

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

test "what a probe sent before it left is taken before the link is lost" {
    const bytes = std.mem.asBytes(&test_report);
    // Two whole frames, with and without the start of a third.
    for ([_]usize{ 0, 1, bytes.len - 1 }) |extra| {
        var device: TestDevice = .{};
        defer if (device.sock_opt) |fd| net.close(fd);
        const probe = try device.attach();
        {
            defer net.close(probe);
            for ([_][]const u8{ bytes, bytes, bytes[0..extra] }) |sent| try std.testing.expectEqual(sent.len, try net.write(probe, sent));
        }
        // Until the link is lost, as the event loop does.
        var turns: usize = 0;
        while (device.sock_opt) |fd| : (turns += 1) {
            try std.testing.expect(turns < 8);
            var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            try std.testing.expectEqual(1, try std.posix.poll(&pfd, 1000));
            try std.testing.expect(pfd[0].revents & std.posix.POLL.HUP != 0);
            try std.testing.expect(device.pump(pfd[0].revents));
        }
        try std.testing.expectEqual(2, device.len);
        for (device.reports[0..device.len]) |report| try std.testing.expectEqualSlices(u8, bytes, std.mem.asBytes(&report));
        try std.testing.expectEqual(0, device.link.read_pos);
    }
}

test "a link goes on while a host name is looked up, and connects once it is found" {
    const Resolver = host_lookup.StandInResolver;
    const hello: proto.Hello = .{};
    var probe: stand_in.Probe = try .init();
    defer probe.deinit();
    const port = try probe.listenOnTcp();
    var endpoint_buf: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&endpoint_buf, "tcp:phone.local:{d}", .{port});
    var hello_buf: [@sizeOf(proto.Hello)]u8 align(@alignOf(proto.Hello)) = undefined;
    var link: Link = .{ .lookup = .{ .look_up = Resolver.lookUp } };
    defer link.deinit();

    // A name nobody answers to: the attempt has failed only once that is known.
    for ([_]bool{ false, true }) |finds| {
        {
            Resolver.hold(finds);
            defer Resolver.release();
            const before_ns = time_compat.nanoTimestamp();
            for (0..100) |_| {
                try std.testing.expectEqual(null, link.reopen(endpoint, &hello_buf));
                try std.testing.expect(time_compat.nanoTimestamp() - before_ns < std.time.ns_per_s);
            }
            try std.testing.expectEqual(0, link.next_retry_at_ns);
            try std.testing.expectEqual(wire.reconnect_min_ms, link.backoff_ms);
        }
        try std.testing.expectEqual(1, Resolver.timesAsked());
        if (finds) break;
        try std.testing.expectEqual(null, link.reopen(endpoint, &hello_buf));
        try std.testing.expect(link.next_retry_at_ns > 0);
        try std.testing.expectEqual(2 * wire.reconnect_min_ms, link.backoff_ms);
        link.retryNow();
    }

    probe.greeting = std.mem.asBytes(&hello);
    const thread = try std.Thread.spawn(.{}, stand_in.Probe.serve, .{&probe});
    const reopened = link.reopen(endpoint, &hello_buf);
    if (reopened) |fd| net.close(fd);
    thread.join();
    try std.testing.expect(reopened != null);
    try std.testing.expectEqual(null, probe.failure);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&hello), &hello_buf);
}

test "a link that is opened waits for its host name" {
    const Resolver = host_lookup.StandInResolver;
    const hello: proto.Hello = .{};
    var probe: stand_in.Probe = try .init();
    defer probe.deinit();
    probe.greeting = std.mem.asBytes(&hello);
    var endpoint_buf: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&endpoint_buf, "tcp:phone.local:{d}", .{try probe.listenOnTcp()});
    var hello_buf: [@sizeOf(proto.Hello)]u8 align(@alignOf(proto.Hello)) = undefined;
    var link: Link = .{ .lookup = .{ .look_up = Resolver.lookUp } };
    defer link.deinit();

    Resolver.hold(true);
    defer Resolver.release();
    const serving = try std.Thread.spawn(.{}, stand_in.Probe.serve, .{&probe});
    const answering = try std.Thread.spawn(.{}, Resolver.releaseOnceAsked, .{1});
    const opened = link.open(endpoint, &hello_buf);
    if (opened) |fd| net.close(fd) else |_| {}
    answering.join();
    serving.join();
    _ = try opened;
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&hello), &hello_buf);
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
