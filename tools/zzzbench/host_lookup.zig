//! Looking up a probe's host name without holding up the caller.
//!
//! Every iOS device is reached by a `.local` name. macOS takes seconds to
//! give up on one that is unplugged, and a lookup cannot be called off. So
//! each runs on a thread of its own, and a caller waits for no longer than it
//! says: the event loop not at all, a command that has nothing to draw for up
//! to `patience_ms`.

const std = @import("std");
const net = @import("net_compat");
const time_compat = @import("time_compat");

/// What a caller that has nothing else to do gives a lookup: macOS gives up
/// on a `.local` name nobody answers to after about as long.
pub const patience_ms: u32 = 5000;

/// How often a waiting caller looks for the answer.
const step_ms: u32 = 5;

/// A DNS name has at most 253 characters.
const host_bytes_max = 253;

pub const Error = net.Error || std.Thread.SpawnError || error{ LookupUnanswered, TooManyLookups };

/// Blocks until the system has answered.
pub const LookUp = *const fn (host: []const u8, port: u16) net.Error!net.Address;

/// One caller's lookup: idle, or waiting for the answer to the one it began.
/// Used by one thread. It may be moved.
pub const Lookup = struct {
    /// Owned until the answer is taken, or `deinit`.
    slot: ?*Slot = null,
    /// Replaced in tests.
    look_up: LookUp = net.Address.initIp4Host,

    /// Gives up a lookup that is under way. Its thread ends when the system
    /// has answered, and frees the slot itself.
    pub fn deinit(self: *Lookup) void {
        if (self.slot) |slot| slot.abandon();
        self.slot = null;
    }

    /// The address of `host`, waiting for up to `wait_ms`. After
    /// `LookupUnanswered` the lookup goes on, and the next call asks for its
    /// answer: that call must name the same host and port. An address written
    /// out needs no lookup.
    pub fn address(self: *Lookup, host: []const u8, port: u16, wait_ms: u32) Error!net.Address {
        if (net.Address.parseIp4(host, port)) |known| return known;
        const slot = self.slot orelse try Slot.begin(self.look_up, host, port);
        self.slot = slot;
        std.debug.assert(std.mem.eql(u8, slot.host(), host) and slot.port == port);

        const deadline_ns = time_compat.nanoTimestamp() + @as(i128, wait_ms) * std.time.ns_per_ms;
        while (!slot.answered()) {
            if (time_compat.nanoTimestamp() >= deadline_ns) return error.LookupUnanswered;
            pause(step_ms);
        }
        self.slot = null;
        return slot.take();
    }
};

/// Every device of a session may have a lookup under way, beside those given
/// up when the devices were changed.
const max_lookups = 16;
var slots: [max_lookups]Slot = @splat(.{});

/// One lookup, shared by the thread that does it and the caller that began it.
/// Whichever is done with it last frees it: `state` says who that is.
const Slot = struct {
    const State = enum(u8) {
        free,
        /// The thread writes `answer`; the caller waits.
        running,
        /// `answer` is the caller's to read, and the slot the caller's to free.
        answered,
        /// The caller has left, and the slot is the thread's to free.
        abandoned,
    };

    state: std.atomic.Value(State) = .init(.free),
    host_buf: [host_bytes_max]u8 = undefined,
    host_len: usize = 0,
    port: u16 = 0,
    answer: net.Error!net.Address = error.SocketError,

    fn begin(look_up: LookUp, name: []const u8, port: u16) Error!*Slot {
        if (name.len == 0 or name.len > host_bytes_max) return error.SocketError;
        const slot = for (&slots) |*slot| {
            if (slot.state.cmpxchgStrong(.free, .running, .acquire, .monotonic) == null) break slot;
        } else return error.TooManyLookups;
        errdefer slot.state.store(.free, .release);
        @memcpy(slot.host_buf[0..name.len], name);
        slot.host_len = name.len;
        slot.port = port;
        const thread = try std.Thread.spawn(.{}, run, .{ slot, look_up });
        thread.detach();
        return slot;
    }

    fn host(self: *const Slot) []const u8 {
        return self.host_buf[0..self.host_len];
    }

    fn run(self: *Slot, look_up: LookUp) void {
        self.answer = look_up(self.host(), self.port);
        if (self.state.cmpxchgStrong(.running, .answered, .release, .monotonic) == null) return;
        self.state.store(.free, .release);
    }

    fn answered(self: *const Slot) bool {
        return self.state.load(.acquire) == .answered;
    }

    fn take(self: *Slot) net.Error!net.Address {
        std.debug.assert(self.answered());
        const answer = self.answer;
        self.state.store(.free, .release);
        return answer;
    }

    fn abandon(self: *Slot) void {
        if (self.state.cmpxchgStrong(.running, .abandoned, .release, .acquire) == null) return;
        // It was answered first, so its thread has left it.
        self.state.store(.free, .release);
    }
};

/// `ms` is less than a second. A signal may cut it short.
fn pause(ms: u32) void {
    const wanted: std.c.timespec = .{ .sec = 0, .nsec = ms * std.time.ns_per_ms };
    _ = std.c.nanosleep(&wanted, null);
}

/// A system resolver that answers when a test lets it.
pub const StandInResolver = struct {
    var held: std.atomic.Value(bool) = .init(false);
    var asked: std.atomic.Value(u32) = .init(0);
    var known: std.atomic.Value(bool) = .init(true);

    /// Hold every lookup from here on until `release`.
    pub fn hold(finds: bool) void {
        asked.store(0, .monotonic);
        known.store(finds, .monotonic);
        held.store(true, .release);
    }

    /// Answer the lookups held, and wait until their threads have left. Those
    /// not given up must have been taken by their callers, or be taken next.
    pub fn release() void {
        held.store(false, .release);
        while (countRunning() > 0) pause(1);
    }

    pub fn timesAsked() u32 {
        return asked.load(.acquire);
    }

    pub fn lookUp(_: []const u8, port: u16) net.Error!net.Address {
        _ = asked.fetchAdd(1, .acq_rel);
        while (held.load(.acquire)) pause(1);
        if (!known.load(.monotonic)) return error.SocketError;
        return .initIp4(.{ 127, 0, 0, 1 }, port);
    }

    fn countRunning() usize {
        var count: usize = 0;
        for (&slots) |*slot| switch (slot.state.load(.acquire)) {
            .running, .abandoned => count += 1,
            .free, .answered => {},
        };
        return count;
    }
};

fn countTaken() usize {
    var count: usize = 0;
    for (&slots) |*slot| count += @intFromBool(slot.state.load(.acquire) != .free);
    return count;
}

test "a caller that cannot wait is told so at once, and has the answer when it is there" {
    for ([_]bool{ true, false }) |finds| {
        StandInResolver.hold(finds);
        var lookup: Lookup = .{ .look_up = StandInResolver.lookUp };
        defer lookup.deinit();
        const before_ns = time_compat.nanoTimestamp();
        for (0..100) |_| try std.testing.expectError(error.LookupUnanswered, lookup.address("phone.local", 7779, 0));
        // A hundred turns of the event loop, against a resolver that never
        // answers. The limit is generous for a busy machine.
        try std.testing.expect(time_compat.nanoTimestamp() - before_ns < std.time.ns_per_s);

        StandInResolver.release();
        // One lookup, however often its answer was asked for.
        try std.testing.expectEqual(1, StandInResolver.timesAsked());
        if (finds) {
            const found = try lookup.address("phone.local", 7779, 0);
            try std.testing.expectEqual(net.Address.initIp4(.{ 127, 0, 0, 1 }, 7779).in, found.in);
        } else {
            try std.testing.expectError(error.SocketError, lookup.address("phone.local", 7779, 0));
        }
        try std.testing.expectEqual(null, lookup.slot);
        try std.testing.expectEqual(0, countTaken());
    }
}

test "a caller that waits has the answer, or is told when its time is up" {
    StandInResolver.hold(true);
    var lookup: Lookup = .{ .look_up = StandInResolver.lookUp };
    defer lookup.deinit();
    const before_ns = time_compat.nanoTimestamp();
    try std.testing.expectError(error.LookupUnanswered, lookup.address("phone.local", 7779, 30));
    try std.testing.expect(time_compat.nanoTimestamp() - before_ns >= 30 * std.time.ns_per_ms);

    StandInResolver.release();
    _ = try lookup.address("phone.local", 7779, patience_ms);
    // The next is a new lookup: the phone may have another address by then.
    _ = try lookup.address("phone.local", 7779, patience_ms);
    try std.testing.expectEqual(2, StandInResolver.timesAsked());
    try std.testing.expectEqual(0, countTaken());
}

test "a lookup given up frees its slot once it is answered, and there are only so many" {
    StandInResolver.hold(true);
    var lookups: [max_lookups]Lookup = @splat(.{ .look_up = StandInResolver.lookUp });
    for (&lookups) |*lookup| try std.testing.expectError(error.LookupUnanswered, lookup.address("phone.local", 7779, 0));
    // Given up or not, a lookup the system is still at keeps its slot.
    for (lookups[1..]) |*lookup| lookup.deinit();
    try std.testing.expectEqual(max_lookups, countTaken());
    var another: Lookup = .{ .look_up = StandInResolver.lookUp };
    try std.testing.expectError(error.TooManyLookups, another.address("phone.local", 7779, 0));
    try std.testing.expectEqual(null, another.slot);

    StandInResolver.release();
    try std.testing.expectEqual(1, countTaken());
    // Answered, and then given up.
    lookups[0].deinit();
    try std.testing.expectEqual(0, countTaken());
    _ = try another.address("phone.local", 7779, patience_ms);
}

test "an address written out is not looked up, nor is a name no system would know" {
    StandInResolver.hold(true);
    defer StandInResolver.release();
    var lookup: Lookup = .{ .look_up = StandInResolver.lookUp };
    defer lookup.deinit();
    const known = try lookup.address("192.0.2.7", 7779, 0);
    try std.testing.expectEqual(net.Address.initIp4(.{ 192, 0, 2, 7 }, 7779).in, known.in);
    for ([_][]const u8{ "", "a" ** (host_bytes_max + 1) }) |name| {
        try std.testing.expectError(error.SocketError, lookup.address(name, 7779, 0));
    }
    try std.testing.expectEqual(0, StandInResolver.timesAsked());
}

test "macOS answers for a name of its own" {
    if (!@import("builtin").os.tag.isDarwin()) return error.SkipZigTest;
    var lookup: Lookup = .{};
    defer lookup.deinit();
    const found = try lookup.address("localhost", 7779, patience_ms);
    try std.testing.expectEqual(net.Address.initIp4(.{ 127, 0, 0, 1 }, 7779).in.addr, found.in.addr);
    try std.testing.expectEqual(std.mem.nativeToBig(u16, 7779), found.in.port);
}
