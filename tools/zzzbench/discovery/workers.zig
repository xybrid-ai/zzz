//! How many hosts discovery asks at once.
//!
//! Each question is an ssh process, its pipes and a thread waiting on them,
//! and an SSH config can name hundreds of hosts. A fixed number of workers
//! takes them in order instead, so a listing's cost at any moment does not
//! grow with its length.

const std = @import("std");

const ssh_transport = @import("../ssh_transport.zig");
const time = @import("time_compat");

/// The most hosts one listing, or one picker, has ssh ask at the same time.
pub const max_workers = 8;

pub const Error = error{ OutOfMemory, Canceled };

/// Call `work(context, index)` for every index below `count`, taken in
/// order, at most `max_workers` calls at a time. Every call has ended when
/// this returns, cancelled or not. `work` stores its own result by index;
/// its first failure is this function's, whatever the calls still running
/// return, and ends the queue: a worker already on its way to an index may
/// take that one, and no other. `context` is shared by the workers: whatever
/// it points to must stand being used from several threads. An `io` without
/// concurrency runs the calls here, one after another.
pub fn forEach(
    io: std.Io,
    count: usize,
    context: anytype,
    comptime work: fn (@TypeOf(context), usize) Error!void,
) Error!void {
    const Queue = struct {
        context: @TypeOf(context),
        count: usize,
        next: std.atomic.Value(usize) = .init(0),
        outcome: Outcome = .{},

        /// A group's task can report nothing but its cancellation, so
        /// `outcome` carries the failure to the caller.
        fn drain(self: *@This()) void {
            while (self.outcome.going()) {
                const index = self.next.fetchAdd(1, .monotonic);
                if (index >= self.count) return;
                work(self.context, index) catch |err| self.outcome.fail(err);
            }
        }
    };
    var queue: Queue = .{ .context = context, .count = count };
    var group: std.Io.Group = .init;
    var started: usize = 0;
    while (started < @min(count, max_workers)) : (started += 1) {
        // `async` would stop at the number of cores; the wait is for the
        // network, not for a core.
        group.concurrent(io, Queue.drain, .{&queue}) catch break;
    }
    if (started == 0) queue.drain();
    try group.await(io);
    return queue.outcome.result();
}

/// How the calls of one `forEach` went: the first failure of any thread, which
/// later ones do not replace.
const Outcome = struct {
    state: std.atomic.Value(State) = .init(.going),

    const State = enum(u8) { going, out_of_memory, canceled };

    fn going(self: *const Outcome) bool {
        return self.state.load(.acquire) == .going;
    }

    fn fail(self: *Outcome, err: Error) void {
        _ = self.state.cmpxchgStrong(.going, switch (err) {
            error.OutOfMemory => .out_of_memory,
            error.Canceled => .canceled,
        }, .release, .monotonic);
    }

    fn result(self: *const Outcome) Error!void {
        return switch (self.state.load(.acquire)) {
            .going => {},
            .out_of_memory => error.OutOfMemory,
            .canceled => error.Canceled,
        };
    }
};

/// For tests: stands where hosts are asked, and counts how many are there at
/// once. Each visitor stays until `max_workers` are in, or everyone expected
/// has come, and leaves only as the latest arrival still inside: answers
/// come back in the reverse of the order they were asked for. Before the
/// first one leaves, the crowd waits a moment for one too many to show up.
pub const TestCrowd = struct {
    io: std.Io,
    expected: usize,
    /// How many may still leave.
    passes: usize = capacity,
    mutex: std.Io.Mutex = .init,
    /// Who came, in order.
    names: [capacity][]const u8 = undefined,
    inside: [capacity]bool = @splat(false),
    arrived: usize = 0,
    present: usize = 0,
    most_present: usize = 0,
    left: usize = 0,
    last_arrival_ns: i128 = 0,

    const capacity = 64;
    const settle_ns = 20 * std.time.ns_per_ms;
    /// Ends a visit nobody else joins: the test then fails instead of hanging.
    const patience_ns = 5 * std.time.ns_per_s;

    pub fn visit(self: *TestCrowd, name: []const u8, limits: ssh_transport.Limits) error{ Canceled, Interrupted, Timeout }!void {
        var patience = limits;
        patience.deadline_ns = @min(limits.deadline_ns, time.nanoTimestamp() + patience_ns);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const turn = self.arrived;
        self.names[turn] = name;
        self.inside[turn] = true;
        self.arrived += 1;
        self.last_arrival_ns = time.nanoTimestamp();
        self.present += 1;
        self.most_present = @max(self.most_present, self.present);
        defer {
            self.inside[turn] = false;
            self.present -= 1;
        }
        while (!self.mayLeave(turn)) try self.pause(patience);
        self.passes -= 1;
        self.left += 1;
    }

    fn mayLeave(self: *const TestCrowd, turn: usize) bool {
        if (self.passes == 0) return false;
        if (std.mem.indexOfScalar(bool, self.inside[turn + 1 .. self.arrived], true) != null) return false;
        if (self.present < max_workers and self.arrived < self.expected) return false;
        return self.left > 0 or time.nanoTimestamp() - self.last_arrival_ns >= settle_ns;
    }

    /// Wait until `count` visitors have come.
    pub fn waitArrived(self: *TestCrowd, count: usize) !void {
        const patience: ssh_transport.Limits = .within(patience_ns);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.arrived < count) try self.pause(patience);
    }

    pub fn allow(self: *TestCrowd, passes: usize) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.passes = passes;
    }

    /// `io` with every launch of `ssh ... -- HOST ...` a visit by HOST, after
    /// which `script` runs in ssh's place with HOST as its `$1`. One crowd
    /// at a time uses each script.
    pub fn launching(self: *TestCrowd, comptime script: []const u8) std.Io {
        const Launches = struct {
            const body = script;
            var crowd: *TestCrowd = undefined;
            var vtable: std.Io.VTable = undefined;

            fn launch(userdata: ?*anyopaque, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
                const host = for (options.argv, 1..) |arg, after| {
                    if (std.mem.eql(u8, arg, "--")) break options.argv[after];
                } else return error.FileNotFound;
                crowd.visit(host, .{}) catch |err| return if (err == error.Canceled) error.Canceled else error.FileNotFound;
                var stand_in = options;
                stand_in.argv = &.{ "/bin/sh", "-c", body, "ssh", host };
                return crowd.io.vtable.processSpawn(userdata, stand_in);
            }
        };
        Launches.crowd = self;
        Launches.vtable = self.io.vtable.*;
        Launches.vtable.processSpawn = Launches.launch;
        return .{ .userdata = self.io.userdata, .vtable = &Launches.vtable };
    }

    /// Let go of the mutex, held on entry and on return, for a moment.
    fn pause(self: *TestCrowd, limits: ssh_transport.Limits) !void {
        self.mutex.unlock(self.io);
        defer self.mutex.lockUncancelable(self.io);
        try limits.check();
        try std.Io.sleep(self.io, .fromMilliseconds(1), .awake);
    }
};

const Tally = struct {
    crowd: *TestCrowd,
    ended: []std.atomic.Value(bool),
    fail_at: ?usize = null,

    const names = [_][]const u8{ "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12", "13", "14", "15", "16", "17", "18", "19" };

    fn visit(self: Tally, index: usize) Error!void {
        if (self.fail_at == index) {
            self.crowd.waitArrived(self.crowd.expected) catch return error.Canceled;
            return error.OutOfMemory;
        }
        self.crowd.visit(names[index], .{}) catch return error.Canceled;
        self.ended[index].store(true, .release);
    }
};

test "twenty calls run eight at a time, in order, and all have ended at the end" {
    const io = std.testing.io;
    var crowd: TestCrowd = .{ .io = io, .expected = 20 };
    var ended: [20]std.atomic.Value(bool) = @splat(.init(false));
    try forEach(io, ended.len, Tally{ .crowd = &crowd, .ended = &ended }, Tally.visit);
    try std.testing.expectEqual(@as(usize, 8), crowd.most_present);
    for (&ended) |*done| try std.testing.expect(done.load(.acquire));
    // The first eight arrive in any order; each one after them is alone in
    // taking the place of one that left.
    for (Tally.names[8..], crowd.names[8..20]) |want, got| try std.testing.expectEqualStrings(want, got);

    // Fewer calls than workers, and none at all.
    var few: TestCrowd = .{ .io = io, .expected = 1 };
    try forEach(io, 1, Tally{ .crowd = &few, .ended = &ended }, Tally.visit);
    try std.testing.expectEqual(@as(usize, 1), few.most_present);
    try forEach(io, 0, Tally{ .crowd = &few, .ended = &ended }, Tally.visit);
    try std.testing.expectEqual(@as(usize, 1), few.arrived);
}

test "a failed call is reported once those running have ended" {
    const io = std.testing.io;
    var crowd: TestCrowd = .{ .io = io, .expected = 7 };
    var ended: [8]std.atomic.Value(bool) = @splat(.init(false));
    try std.testing.expectError(error.OutOfMemory, forEach(io, ended.len, Tally{ .crowd = &crowd, .ended = &ended, .fail_at = 0 }, Tally.visit));
    try std.testing.expectEqual(@as(usize, 7), crowd.left);
    try std.testing.expectEqual(@as(usize, 0), crowd.present);
}

test "of two failed calls the first is reported, whichever it is" {
    var none: Outcome = .{};
    try std.testing.expect(none.going());
    try none.result();
    for ([_][2]Error{ .{ error.OutOfMemory, error.Canceled }, .{ error.Canceled, error.OutOfMemory } }) |failures| {
        var outcome: Outcome = .{};
        for (failures) |err| outcome.fail(err);
        try std.testing.expect(!outcome.going());
        try std.testing.expectEqual(failures[0], if (outcome.result()) |_| error.NoFailure else |err| @as(anyerror, err));
    }
}

test "cancelling the caller ends the calls running and starts none of those waiting" {
    const io = std.testing.io;
    var crowd: TestCrowd = .{ .io = io, .expected = 20, .passes = 0 };
    var ended: [20]std.atomic.Value(bool) = @splat(.init(false));
    const all = struct {
        fn run(run_io: std.Io, tally: Tally) Error!void {
            return forEach(run_io, tally.ended.len, tally, Tally.visit);
        }
    };
    var future = try io.concurrent(all.run, .{ io, Tally{ .crowd = &crowd, .ended = &ended } });
    crowd.waitArrived(8) catch {};
    try std.testing.expectError(error.Canceled, future.cancel(io));
    try std.testing.expectEqual(@as(usize, 8), crowd.arrived);
    try std.testing.expectEqual(@as(usize, 0), crowd.present);
}

test "without concurrency the calls run one after another, up to the first that fails" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const Order = struct {
        next: usize = 0,
        fail_at: ?usize = null,

        fn step(self: *@This(), index: usize) Error!void {
            if (self.next != index) return error.Canceled;
            self.next += 1;
            if (self.fail_at == index) return error.OutOfMemory;
        }
    };
    var order: Order = .{};
    try forEach(threaded.io(), 20, &order, Order.step);
    try std.testing.expectEqual(@as(usize, 20), order.next);
    var failing: Order = .{ .fail_at = 3 };
    try std.testing.expectError(error.OutOfMemory, forEach(threaded.io(), 20, &failing, Order.step));
    try std.testing.expectEqual(@as(usize, 4), failing.next);
}
