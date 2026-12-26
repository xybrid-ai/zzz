//! Owned local children. One waiter, bounded cleanup, and preserved exit status.
const std = @import("std");
const time = @import("time_compat");

pub var cleanup_unverified: std.atomic.Value(bool) = .init(false);

pub fn now() i128 {
    return time.nanoTimestamp();
}

/// A deadline and an interrupt flag for one operation. The default has neither.
pub const Limits = struct {
    deadline_ns: i128 = std.math.maxInt(i128),
    interrupted: ?*const std.atomic.Value(bool) = null,

    pub fn within(duration_ns: i128) Limits {
        return .{ .deadline_ns = now() + duration_ns };
    }

    pub fn check(self: Limits) error{ Interrupted, Timeout }!void {
        if (self.interrupted) |flag| if (flag.load(.acquire)) return error.Interrupted;
        if (now() >= self.deadline_ns) return error.Timeout;
    }
};

/// Zig 0.16 reports a failed execve without the child's pid, so nothing can
/// reap it: each failed launch would leave a zombie and its pipes behind.
/// Started through a fixed system shell instead, a missing, replaced or
/// unrunnable program is that shell's ordinary exit, which `poll` reaps; on
/// success the shell has become the program, under the same pid.
const launcher = [_][]const u8{ "/bin/sh", "-c", "exec \"$@\"", "zzzbench" };
const max_argv = 64;

pub fn spawn(io: std.Io, options: std.process.SpawnOptions) !std.process.Child {
    if (options.argv.len > max_argv) return error.TooManyArguments;
    var argv: [launcher.len + max_argv][]const u8 = undefined;
    argv[0..launcher.len].* = launcher;
    @memcpy(argv[launcher.len..][0..options.argv.len], options.argv);
    var launched = options;
    launched.argv = argv[0 .. launcher.len + options.argv.len];
    return std.process.spawn(io, launched);
}

pub fn closePipes(child: *std.process.Child, io: std.Io) void {
    inline for (.{ "stdin", "stdout", "stderr" }) |name| {
        if (@field(child, name)) |file| file.close(io);
        @field(child, name) = null;
    }
}

/// Only the owner may call this; never signal a PID after this reaps it.
pub fn poll(child: *std.process.Child) !?std.process.Child.Term {
    const pid = child.id orelse return error.ChildAlreadyReaped;
    var status: c_int = 0;
    while (true) {
        const rc = std.c.waitpid(pid, &status, std.c.W.NOHANG);
        if (rc == 0) return null;
        if (rc > 0) {
            child.id = null;
            return std.Io.Threaded.statusToTerm(@bitCast(status));
        }
        switch (std.posix.errno(rc)) {
            .INTR => continue,
            .CHILD => {
                child.id = null;
                return error.ChildAlreadyReaped;
            },
            else => return error.ChildWaitFailed,
        }
    }
}

/// Reap `child` within `limits`. It is polled first, so an exit that lands
/// on the deadline still counts.
pub fn wait(child: *std.process.Child, io: std.Io, limits: Limits) !std.process.Child.Term {
    while (true) {
        if (try poll(child)) |term| return term;
        try limits.check();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
}

/// Errors are observable: an uninterruptible child is not reported as reaped.
pub fn end(child: *std.process.Child, io: std.Io, grace_ms: u32) !void {
    defer closePipes(child, io);
    if (child.id == null) return;
    if (try poll(child) != null) return;
    try std.posix.kill(child.id.?, .CONT);
    std.posix.kill(child.id.?, .TERM) catch {};
    _ = wait(child, io, .within(@as(i128, grace_ms) * std.time.ns_per_ms)) catch |err| {
        if (err != error.Timeout) return err;
        std.posix.kill(child.id.?, .KILL) catch {};
        _ = wait(child, io, .within(std.time.ns_per_s)) catch return error.ChildReapTimeout;
        return;
    };
}

pub fn cleanup(child: *std.process.Child, io: std.Io) void {
    end(child, io, 200) catch |err| {
        cleanup_unverified.store(true, .release);
        std.debug.print("zzzbench: a child process could not be ended: {s}\n", .{@errorName(err)});
    };
}

pub const Output = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: Output, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

const stderr_limit = 64 * 1024;

/// Both of `child`'s output streams to their end, then its exit status, all
/// within `limits`. The deadline is the limits' own; each wait for output
/// lasts at most 100 ms, so the interrupt flag is seen while a quiet child
/// keeps its streams open.
pub fn collect(gpa: std.mem.Allocator, io: std.Io, child: *std.process.Child, stdout_limit: usize, limits: Limits) !Output {
    return collectUntil(gpa, io, child, stdout_limit, limits, null);
}

/// `collect`, with `child`'s stdin held open, unwritten, until `answer_bytes`
/// of stdout are in, and closed then. A program that takes the end of its
/// input for its caller leaving sees none before it has answered.
pub fn collectAnswered(gpa: std.mem.Allocator, io: std.Io, child: *std.process.Child, stdout_limit: usize, limits: Limits, answer_bytes: usize) !Output {
    return collectUntil(gpa, io, child, stdout_limit, limits, answer_bytes);
}

fn collectUntil(gpa: std.mem.Allocator, io: std.Io, child: *std.process.Child, stdout_limit: usize, limits: Limits, answer_bytes: ?usize) !Output {
    var streams: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(gpa, io, streams.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();
    while (true) {
        try limits.check();
        if (answer_bytes) |bytes| if (child.stdin != null and reader.reader(0).buffered().len >= bytes) {
            child.stdin.?.close(io);
            child.stdin = null;
        };
        reader.fill(64, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch |err| switch (err) {
            error.EndOfStream => break,
            error.Timeout => continue,
            else => |e| return e,
        };
        if (reader.reader(0).buffered().len > stdout_limit) return error.StreamTooLong;
        if (reader.reader(1).buffered().len > stderr_limit) return error.StreamTooLong;
    }
    try reader.checkAnyError();
    const term = try wait(child, io, limits);
    const stdout = try reader.toOwnedSlice(0);
    errdefer gpa.free(stdout);
    const stderr = try reader.toOwnedSlice(1);
    return .{ .term = term, .stdout = stdout, .stderr = stderr };
}

/// `argv` to its exit within `timeout_ms`, both streams collected.
pub fn capture(
    gpa: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    timeout_ms: u32,
    environ_map: ?*const std.process.Environ.Map,
) !Output {
    var child = try spawn(io, .{ .argv = argv, .environ_map = environ_map, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe });
    defer cleanup(&child, io);
    return collect(gpa, io, &child, 64 * 1024, .within(@as(i128, timeout_ms) * std.time.ns_per_ms));
}

test "bounded capture preserves the exit status and both streams" {
    const result = try capture(std.testing.allocator, std.testing.io, &.{ "/bin/sh", "-c", "printf out; printf err >&2; exit 23" }, 1000, null);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("out", result.stdout);
    try std.testing.expectEqualStrings("err", result.stderr);
    try std.testing.expectEqual(@as(u8, 23), result.term.exited);
}

test "an answered collect ends the input only once the answer is in" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // Ends its input after the answer: the child goes on to its exit.
    var answering = try spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "printf hello; cat >/dev/null; printf ' done'" }, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
    defer cleanup(&answering, io);
    const result = try collectAnswered(gpa, io, &answering, 1024, .within(5 * std.time.ns_per_s), "hello".len);
    defer result.deinit(gpa);
    try std.testing.expectEqualStrings("hello done", result.stdout);
    try std.testing.expectEqual(@as(u8, 0), result.term.exited);
    // Never before it: a child that waits for the end of input first never
    // answers, and the deadline is what ends the wait.
    var waiting = try spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "cat >/dev/null; printf hello" }, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
    defer cleanup(&waiting, io);
    try std.testing.expectError(error.Timeout, collectAnswered(gpa, io, &waiting, 1024, .within(300 * std.time.ns_per_ms), "hello".len));
}

test "EOF does not turn an unexited TERM ignoring child into an unbounded wait" {
    const started = now();
    try std.testing.expectError(error.Timeout, capture(std.testing.allocator, std.testing.io, &.{
        "/bin/sh", "-c", "trap '' TERM; exec 1>&- 2>&-; while :; do :; done",
    }, 80, null));
    try std.testing.expect(now() - started < 2 * std.time.ns_per_s);
}

test "a program that is not there is an ordinary, reaped exit" {
    for (0..3) |_| {
        const result = try capture(std.testing.allocator, std.testing.io, &.{"/no-such-zzzbench-tool"}, 1000, null);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.term == .exited and (result.term.exited == 126 or result.term.exited == 127));
    }
}

fn openDescriptors(io: std.Io) !usize {
    var dir = try std.Io.Dir.openDirAbsolute(io, if (@import("builtin").os.tag == .linux) "/proc/self/fd" else "/dev/fd", .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(io)) |_| count += 1;
    return count;
}

test "100 bad executable launches leave no owned zombies or descriptors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(io, "tool", .{ .permissions = .fromMode(0o700) });
    try file.writeStreamingAll(io, "#!/no-such-zzzbench-interpreter\n");
    file.close(io);
    const path = try tmp.dir.realPathFileAlloc(io, "tool", gpa);
    defer gpa.free(path);
    // Warm Io's lazily initialized process resources before the baseline.
    const warm = try capture(gpa, io, &.{ "/bin/sh", "-c", "exit 0" }, 1000, null);
    warm.deinit(gpa);
    const baseline = try openDescriptors(io);
    for (0..100) |i| {
        if (i == 33) {
            file = try tmp.dir.createFile(io, "tool", .{ .permissions = .fromMode(0o700) });
            try file.writeStreamingAll(io, "\x7fnot-an-executable\n");
            file.close(io);
        }
        if (i == 66) try tmp.dir.deleteFile(io, "tool");
        var child = try spawn(io, .{ .argv = &.{path}, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
        defer cleanup(&child, io);
        const pid = child.id.?;
        const term = try wait(&child, io, .within(std.time.ns_per_s));
        try std.testing.expect(term == .exited and term.exited != 0);
        closePipes(&child, io);
        var status: c_int = 0;
        const rc = std.c.waitpid(pid, &status, std.c.W.NOHANG);
        try std.testing.expectEqual(@as(c_int, -1), rc);
        try std.testing.expectEqual(std.posix.E.CHILD, std.posix.errno(rc));
    }
    try std.testing.expectEqual(baseline, try openDescriptors(io));
}
