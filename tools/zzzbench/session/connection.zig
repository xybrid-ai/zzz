//! The session's own probe: its connection, and the Hello the dashboard is
//! titled by.

const std = @import("std");
const net = @import("net_compat");
const proto = @import("proto");

const stand_in = @import("../stand_in.zig");
const wire = @import("../wire.zig");
const Link = @import("../link.zig").Link;

/// The connection to the primary: the first device of the session, whose
/// Hello the dashboard is titled by.
///
/// It must not move once `connect` has been called. The session's
/// `engine.model` and everything else read out of `hello()` point into
/// `hello_buf`. They stay valid until another Hello has arrived whole, or
/// `deinit`: losing the connection, or failing to get it back, changes nothing.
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

/// `connect` or `tryReconnect` against `probe`, for as long as `connection` is
/// open; the caller drops it, then joins the thread.
fn greet(probe: *stand_in.Probe, greeting: []const u8) !std.Thread {
    probe.greeting = greeting;
    return std.Thread.spawn(.{}, stand_in.Probe.serve, .{probe});
}

fn testHello(device_name: []const u8, model_name: []const u8) proto.Hello {
    var hello: proto.Hello = .{ .has_engine = 1 };
    @memcpy(hello.device_name[0..device_name.len], device_name);
    @memcpy(hello.model_name[0..model_name.len], model_name);
    return hello;
}

test "a connection reads a Hello, asks for the hardware once, and is empty without one" {
    const hello = testHello("test-device", "");
    var foreign = hello;
    foreign.magic ^= 1;
    var probe: stand_in.Probe = try .init();
    defer probe.deinit();
    for ([_]struct { sent: *const proto.Hello, failure: ?anyerror }{
        .{ .sent = &hello, .failure = null },
        .{ .sent = &foreign, .failure = error.BadHelloMagic },
    }) |case| {
        const thread = try greet(&probe, std.mem.asBytes(case.sent));
        var connection: Connection = .{ .endpoint = probe.endpoint };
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
            try std.testing.expectEqualStrings("", probe.received());
            try std.testing.expectEqualStrings("", proto.Hello.nameSlice(&connection.hello().device_name));
            continue;
        }
        const request: proto.HardwareInfoRequest = .{};
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&request), probe.received());
        try std.testing.expectEqualStrings("test-device", proto.Hello.nameSlice(&connection.hello().device_name));
        try std.testing.expectEqual(@as(usize, 0), connection.link.read_pos);
        try std.testing.expectEqual(wire.reconnect_min_ms, connection.link.backoff_ms);
    }
}

test "what was read out of the last Hello outlasts an attempt to connect that gets no other" {
    const last = testHello("phone one", "Delta-4B");
    const next = testHello("phone two", "Half-9B");
    var foreign = next;
    foreign.magic ^= 1;
    var newer = next;
    newer.version += 1;
    var probe: stand_in.Probe = try .init();
    defer probe.deinit();
    var connection: Connection = .{ .endpoint = probe.endpoint };
    defer connection.deinit();

    const first = try greet(&probe, std.mem.asBytes(&last));
    const connected = connection.connect();
    connection.drop();
    first.join();
    try connected;
    // As the session's `engine.model` keeps it.
    const model = proto.Hello.nameSlice(&connection.hello().model_name);

    for ([_][]const u8{
        "",
        std.mem.asBytes(&next)[0 .. @sizeOf(proto.Hello) - 1],
        std.mem.asBytes(&foreign),
        std.mem.asBytes(&newer),
    }) |greeting| {
        connection.link.retryNow();
        const thread = try greet(&probe, greeting);
        const reconnected = connection.tryReconnect();
        connection.drop();
        thread.join();
        try std.testing.expectEqual(null, probe.failure);
        try std.testing.expect(!reconnected);
        try std.testing.expectEqualStrings("Delta-4B", model);
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&last), std.mem.asBytes(connection.hello()));
    }

    connection.link.retryNow();
    const thread = try greet(&probe, std.mem.asBytes(&next));
    const reconnected = connection.tryReconnect();
    connection.drop();
    thread.join();
    try std.testing.expect(reconnected);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&next), std.mem.asBytes(connection.hello()));
}
