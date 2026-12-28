//! The bench's local children: device tools, ssh, probes and engines. Each has
//! one owner, which is its only waiter; every wait has a limit; both output
//! streams are read while it runs; and its exit status is kept apart from
//! what went wrong on this side.
//!
//! `run` is for a child that is started, read and done with. Whoever keeps
//! one longer starts it with `spawn` and ends it with `end` or `cleanup`.
const std = @import("std");
const time = @import("time_compat");
const tui = @import("tuiz");

const StandIn = @import("stand_in.zig").StandIn;
const tty = @import("tty.zig");

/// How long a question to a device or a local tool may take. adb, devicectl,
/// lsof and ps answer in moments; one that has not by then is wedged.
pub const query_timeout_ms: u32 = 10 * std.time.ms_per_s;

/// How long an upload may go without progress, over adb or ssh. How long the
/// whole of it takes has no limit: that depends on the file and the link.
pub const transfer_idle_ms: u32 = 5 * std.time.ms_per_min;

/// Set, by whichever thread owned it, once a child could not be ended, and
/// never cleared. The SSH check claims no clean exit after that.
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
const launcher = [_][]const u8{ "/bin/sh", "-c", "exec \"$@\"" };

/// What that shell calls itself in its messages. With the bench's process ID in
/// it, since a program may begin a message of its own with any fixed name.
fn launcherName(buf: *[32]u8) []const u8 {
    return std.fmt.bufPrint(buf, "zzzbench-launch-{d}", .{std.c.getpid()}) catch unreachable;
}
const max_argv = 64;

pub fn spawn(io: std.Io, options: std.process.SpawnOptions) !std.process.Child {
    if (options.argv.len > max_argv) return error.TooManyArguments;
    var name: [32]u8 = undefined;
    const ahead = launcher ++ .{launcherName(&name)};
    var argv: [ahead.len + max_argv][]const u8 = undefined;
    argv[0..ahead.len].* = ahead;
    @memcpy(argv[ahead.len..][0..options.argv.len], options.argv);
    var launched = options;
    launched.argv = argv[0 .. ahead.len + options.argv.len];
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

/// Ask `child` to leave, kill it after `grace_ms`, and reap it. Errors are
/// observable: an uninterruptible child is not reported as reaped. A cancelled
/// task still ends its child, since nothing else will.
pub fn end(child: *std.process.Child, io: std.Io, grace_ms: u32) !void {
    defer closePipes(child, io);
    if (child.id == null) return;
    if (try poll(child) != null) return;
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    std.posix.kill(child.id.?, .CONT) catch {};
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
        tty.diag("zzzbench: a child process could not be ended: {s}\n", .{@errorName(err)});
    };
}

/// What a child wrote and how it ended. `deinit` frees the streams, with the
/// allocator they were collected with.
pub const Output = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: Output, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }

    pub fn succeeded(self: Output) bool {
        return self.term == .exited and self.term.exited == 0;
    }
};

/// What is kept of a stream unless its reader says otherwise.
const default_output_bytes = 64 * 1024;

/// What becomes of output past its limit.
pub const Overflow = enum {
    /// It ends the run with `error.StreamTooLong`.
    fail,
    /// It pushes out the oldest bytes: the end of the stream is kept.
    drop_oldest,
};

/// A look at a child's work from outside, for progress it does not print.
pub const Watch = struct {
    context: *anyopaque,
    /// From the end of one look to the start of the next.
    interval_ms: u32,
    /// Whether the work has moved on since the last look. The child's output
    /// waits meanwhile, so a look ends within `left_ms`, which is what the
    /// run has left if it finds nothing new.
    advanced: *const fn (context: *anyopaque, left_ms: u32) error{ OutOfMemory, Canceled }!bool,
};

/// What bounds a run, and what is kept of its output.
pub const RunOptions = struct {
    /// From launch to exit. Null for work of unknown length, which `idle_ms`
    /// bounds instead.
    timeout_ms: ?u32 = query_timeout_ms,
    /// Without progress: no output, and nothing new to `watch`.
    idle_ms: ?u32 = null,
    watch: ?Watch = null,
    interrupted: ?*const std.atomic.Value(bool) = null,
    stdout_limit: usize = default_output_bytes,
    stderr_limit: usize = default_output_bytes,
    overflow: Overflow = .fail,
    /// Null inherits the bench's environment. Its `PATH` finds the program.
    environ_map: ?*const std.process.Environ.Map = null,
};

/// How a local tool is asked something. Tests shorten the limit, and put a
/// stand-in for the tool on a `PATH` of their own.
pub const Query = struct {
    timeout_ms: u32 = query_timeout_ms,
    environ_map: ?*const std.process.Environ.Map = null,
    on_timeout: ?OnTimeout = reportTimeout,
};

/// Told of a command that ran out of time. Null, where one is expected, leaves
/// it to the caller to say so.
pub const OnTimeout = *const fn (argv: []const []const u8, timeout_ms: u32) void;

/// `argv` to its exit, both streams collected; the caller frees them. However
/// this returns, the child has been ended and reaped. Its limits are errors of
/// their own: `Timeout`, `Stalled` for `idle_ms`, `StreamTooLong` and
/// `Interrupted`. So is `ProgramMissing`, for a program that is not there or
/// cannot be executed. Any exit status at all is a result.
pub fn run(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8, options: RunOptions) !Output {
    std.debug.assert(options.timeout_ms != null or options.idle_ms != null);
    var limits: Limits = if (options.timeout_ms) |ms| .within(nanoseconds(ms)) else .{};
    limits.interrupted = options.interrupted;
    try limits.check();
    var child = spawn(io, .{
        .argv = argv,
        .environ_map = options.environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| switch (err) {
        // Not even the shell that would have started it.
        error.FileNotFound => return error.ProgramMissing,
        else => |e| return e,
    };
    defer cleanup(&child, io);
    const output = try collectWith(gpa, io, &child, .{
        .limits = limits,
        .idle_ms = options.idle_ms,
        .watch = options.watch,
        .stdout_limit = options.stdout_limit,
        .stderr_limit = options.stderr_limit,
        .overflow = options.overflow,
    });
    if (neverLaunched(output)) {
        output.deinit(gpa);
        return error.ProgramMissing;
    }
    return output;
}

/// `run` with nothing but a time limit to choose.
pub fn capture(
    gpa: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    timeout_ms: u32,
    environ_map: ?*const std.process.Environ.Map,
) !Output {
    return run(gpa, io, argv, .{ .timeout_ms = timeout_ms, .environ_map = environ_map });
}

/// Whether it was the launcher that exited, for want of a program to become:
/// it says so under its own name, after whatever it had to say as it started.
/// The status alone does not tell: a program may exit with 126 or 127 too, and
/// macOS's shell with 1 when it is the program's interpreter that is not there.
fn neverLaunched(output: Output) bool {
    if (output.term != .exited or output.succeeded()) return false;
    var buf: [32]u8 = undefined;
    const name = launcherName(&buf);
    var lines = std.mem.splitScalar(u8, output.stderr, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, name) and std.mem.startsWith(u8, line[name.len..], ":")) return true;
    }
    return false;
}

fn nanoseconds(ms: u32) i128 {
    return @as(i128, ms) * std.time.ns_per_ms;
}

/// Say on stderr that `argv` ran out of time, for a caller whose own error
/// cannot.
pub fn reportTimeout(argv: []const []const u8, timeout_ms: u32) void {
    var buf: [512]u8 = undefined;
    var line: std.Io.Writer = .fixed(&buf);
    writeTimeout(&line, argv, timeout_ms) catch {};
    tty.diag("{s}", .{line.buffered()});
}

/// The line `reportTimeout` prints. A device chose part of `argv`, so it is
/// sanitized.
pub fn writeTimeout(writer: *std.Io.Writer, argv: []const []const u8, timeout_ms: u32) std.Io.Writer.Error!void {
    var buf: [256]u8 = undefined;
    try writer.print("zzzbench: `{s}` did not answer within {d} s\n", .{ commandLine(&buf, argv), timeout_ms / std.time.ms_per_s });
}

/// `argv` joined by spaces, sanitized, in `buf`, which the result borrows. One
/// too long for it ends in " ...".
fn commandLine(buf: []u8, argv: []const []const u8) []const u8 {
    const cut = " ...";
    var line: std.Io.Writer = .fixed(buf[0 .. buf.len - cut.len]);
    for (argv, 0..) |arg, i| {
        line.print("{s}{f}", .{ if (i > 0) " " else "", tty.safe(arg) }) catch {
            const shown = tui.cell.trimPartialCodepoint(line.buffered()).len;
            @memcpy(buf[shown..][0..cut.len], cut);
            return buf[0 .. shown + cut.len];
        };
    }
    return line.buffered();
}

/// Both of `child`'s output streams to their end or its exit, whichever is
/// later for its own output, all within `limits`.
pub fn collect(gpa: std.mem.Allocator, io: std.Io, child: *std.process.Child, stdout_limit: usize, limits: Limits) !Output {
    return collectWith(gpa, io, child, .{ .limits = limits, .stdout_limit = stdout_limit });
}

/// `collect`, with `child`'s stdin held open, unwritten, until `answer_bytes`
/// of stdout are in, and closed then. A program that takes the end of its
/// input for its caller leaving sees none before it has answered.
pub fn collectAnswered(gpa: std.mem.Allocator, io: std.Io, child: *std.process.Child, stdout_limit: usize, limits: Limits, answer_bytes: usize) !Output {
    return collectWith(gpa, io, child, .{ .limits = limits, .stdout_limit = stdout_limit, .answer_bytes = answer_bytes });
}

const Collecting = struct {
    limits: Limits,
    idle_ms: ?u32 = null,
    watch: ?Watch = null,
    stdout_limit: usize,
    stderr_limit: usize = default_output_bytes,
    overflow: Overflow = .fail,
    answer_bytes: ?usize = null,
    /// How long a gone child's pipes are read for what it left in them, which
    /// is a pipe's worth. Only a process it started that goes on writing gets
    /// there.
    drain_ms: u32 = std.time.ms_per_s,
};

/// The longest wait for output: a quiet child's exit and the interrupt flag
/// are seen this soon.
const longest_wait_ns: i128 = 100 * std.time.ns_per_ms;

/// The child decides when this is over, not its pipes. One that closes them
/// and runs on is waited for, within the limits. One that exits while a
/// process it started still holds them is done: what it wrote is in the pipes
/// by then and is read, and that process is not waited for. What it writes
/// meanwhile cannot be told from the child's own output, and counts towards
/// the same limits: cut off at them, the child's own could be missing its end.
fn collectWith(gpa: std.mem.Allocator, io: std.Io, child: *std.process.Child, options: Collecting) !Output {
    var streams: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(gpa, io, streams.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();
    const never = std.math.maxInt(i128);
    var stalled_ns = if (options.idle_ms) |ms| now() + nanoseconds(ms) else never;
    var look_ns = if (options.watch) |watch| now() + nanoseconds(watch.interval_ms) else never;
    var drained_ns: i128 = never;
    var exit: ?std.process.Child.Term = null;
    var reading = true;
    while (true) {
        // Before the limits, so an exit that lands on one still counts.
        if (exit == null) {
            exit = try poll(child);
            if (exit != null) drained_ns = now() + nanoseconds(options.drain_ms);
        }
        if (exit != null and (!reading or now() >= drained_ns)) break;
        var wait_ns: i128 = 0;
        // Judged once the pipes have been read and any look due has been
        // taken: this thread may have been late, not the child.
        var stalled = false;
        if (exit == null) {
            try options.limits.check();
            const now_ns = now();
            stalled = now_ns >= stalled_ns;
            const next_ns = @min(options.limits.deadline_ns, stalled_ns, look_ns);
            wait_ns = std.math.clamp(next_ns - now_ns, 0, longest_wait_ns);
        }
        if (options.answer_bytes) |bytes| if (child.stdin != null and reader.reader(0).bufferedLen() >= bytes) {
            child.stdin.?.close(io);
            child.stdin = null;
        };

        if (reading) {
            const before = kept(&reader);
            reader.fill(64, .{ .duration = .{ .raw = .fromNanoseconds(@intCast(wait_ns)), .clock = .awake } }) catch |err| switch (err) {
                error.EndOfStream => reading = false,
                error.Timeout => reading = exit == null,
                else => |e| return e,
            };
            // At once: a stream that failed is not read again, and a child
            // still writing to it would wait for the deadline.
            try reader.checkAnyError();
            if (options.idle_ms) |ms| if (kept(&reader) > before) {
                stalled_ns = now() + nanoseconds(ms);
                stalled = false;
            };
            try limitOutput(reader.reader(0), options.stdout_limit, options.overflow);
            try limitOutput(reader.reader(1), options.stderr_limit, options.overflow);
        } else {
            try std.Io.sleep(io, .fromNanoseconds(@intCast(@min(wait_ns, 5 * std.time.ns_per_ms))), .awake);
        }

        if (exit == null and now() >= look_ns) {
            const watch = options.watch.?;
            const left_ns = @min(options.limits.deadline_ns, stalled_ns) - now();
            const left_ms = std.math.clamp(@divTrunc(left_ns, std.time.ns_per_ms), 1, std.math.maxInt(u32));
            if (try watch.advanced(watch.context, @intCast(left_ms))) {
                if (options.idle_ms) |ms| stalled_ns = now() + nanoseconds(ms);
                stalled = false;
            }
            look_ns = now() + nanoseconds(watch.interval_ms);
        }
        if (stalled) return error.Stalled;
    }
    // A stream someone else still holds has a read outstanding into the buffer
    // handed over here.
    reader.batch.cancel(io);
    const stdout = try reader.toOwnedSlice(0);
    errdefer gpa.free(stdout);
    const stderr = try reader.toOwnedSlice(1);
    return .{ .term = exit.?, .stdout = stdout, .stderr = stderr };
}

/// Bytes of both streams held now. Only a read changes it, until
/// `limitOutput`.
fn kept(reader: *std.Io.File.MultiReader) usize {
    return reader.reader(0).bufferedLen() + reader.reader(1).bufferedLen();
}

fn limitOutput(stream: *std.Io.Reader, limit: usize, overflow: Overflow) error{StreamTooLong}!void {
    const excess = stream.bufferedLen() -| limit;
    if (excess == 0) return;
    switch (overflow) {
        .fail => return error.StreamTooLong,
        .drop_oldest => stream.toss(excess),
    }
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
        "/bin/sh", "-c", "trap '' TERM; exec 1>&- 2>&-; exec sleep 30",
    }, 80, null));
    try std.testing.expect(now() - started < 2 * std.time.ns_per_s);
}

test "a program that cannot be started is no exit status, and one that exits 127 is" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tool: StandIn = try .init("tool", "echo 'tool: not found' >&2; exit \"$1\"");
    defer tool.deinit();
    // Not a program, an interpreter that is not there, and no permission. A
    // shell may go on along PATH past the second, so no system has its name.
    try tool.tmp.dir.createDir(io, "directory", .default_dir);
    try tool.tmp.dir.writeFile(io, .{ .sub_path = "data", .data = "example" });
    const script = try tool.tmp.dir.createFile(io, "zzzbench-without-interpreter", .{ .permissions = .fromMode(0o700) });
    try script.writeStreamingAll(io, "#!/no-such-zzzbench-interpreter\n");
    script.close(io);
    for ([_][]const u8{ "no-such-zzzbench-tool", "/no-such-zzzbench-tool", "./", "zzzbench-without-interpreter" }) |program| {
        try std.testing.expectError(error.ProgramMissing, run(gpa, io, &.{program}, .{ .environ_map = &tool.environ }));
    }
    // What macOS's shell makes of the last one, on any system.
    // A shell that is bash may have something to say about the locale first.
    var name: [32]u8 = undefined;
    for ([_][]const u8{ "", "/bin/sh: warning: setlocale: LC_ALL: cannot change locale (en_US.UTF-8)\n" }) |first| {
        const said = try std.mem.concat(gpa, u8, &.{ first, launcherName(&name), ": /bin/tool: /no-such-zzzbench-interpreter: bad interpreter: No such file or directory\n" });
        defer gpa.free(said);
        try std.testing.expect(neverLaunched(.{ .term = .{ .exited = 1 }, .stdout = &.{}, .stderr = said }));
    }
    const data = try std.fs.path.join(gpa, &.{ tool.dir, "data" });
    defer gpa.free(data);
    try std.testing.expectError(error.ProgramMissing, run(gpa, io, &.{data}, .{}));
    for ([_][]const u8{ "126", "127" }) |status| {
        const result = try run(gpa, io, &.{ "tool", status }, .{ .environ_map = &tool.environ });
        defer result.deinit(gpa);
        try std.testing.expectEqual(try std.fmt.parseInt(u8, status, 10), result.term.exited);
        try std.testing.expectEqualStrings("tool: not found\n", result.stderr);
    }
    // Nor is one that begins its message as the launcher would.
    {
        var like: StandIn = try .init("tool", "echo 'zzzbench-launch: unexpected input' >&2; exit 1");
        defer like.deinit();
        const result = try run(gpa, io, &.{"tool"}, .{ .environ_map = &like.environ });
        defer result.deinit(gpa);
        try std.testing.expectEqual(1, result.term.exited);
        try std.testing.expectEqualStrings("zzzbench-launch: unexpected input\n", result.stderr);
    }
    try tool.expectNothingLeft();
}

test "a child that never exits is ended at the deadline, whatever it does with its streams" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tool: StandIn = try .init("tool",
        \\case "$1" in
        \\  closed) exec 1>&- 2>&- ;;
        \\  stubborn) trap '' TERM ;;
        \\esac
        \\exec sleep 30
    );
    defer tool.deinit();
    for ([_][]const u8{ "quiet", "closed", "stubborn" }) |behaviour| {
        const started = now();
        try std.testing.expectError(error.Timeout, run(gpa, io, &.{ "tool", behaviour }, .{ .timeout_ms = 100, .environ_map = &tool.environ }));
        const elapsed = now() - started;
        try std.testing.expect(elapsed >= 100 * std.time.ns_per_ms and elapsed < 2 * std.time.ns_per_s);
    }
    try tool.expectNothingLeft();
}

test "a child that closes its streams first is waited for to its exit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tool: StandIn = try .init("tool", "echo last; exec 1>&- 2>&-; sleep 0.1; exit 5");
    defer tool.deinit();
    const result = try run(gpa, io, &.{"tool"}, .{ .timeout_ms = 5000, .environ_map = &tool.environ });
    defer result.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 5), result.term.exited);
    try std.testing.expectEqualStrings("last\n", result.stdout);
    try tool.expectNothingLeft();
}

test "a process the child leaves behind with its pipes does not hold up its result" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tool: StandIn = try .init("tool",
        \\echo out; echo err >&2
        \\if [ "$1" = quiet ]; then sleep 5 & else while :; do echo noise; done & fi
        \\echo $! >>"$STAND_IN/left"
        \\exit 3
    );
    defer tool.deinit();
    defer {
        var buf: [64]u8 = undefined;
        var left = std.mem.tokenizeScalar(u8, tool.read("left", &buf) catch "", '\n');
        while (left.next()) |pid| std.posix.kill(std.fmt.parseInt(std.posix.pid_t, pid, 10) catch continue, .KILL) catch {};
    }
    const started = now();
    const quiet = try run(gpa, io, &.{ "tool", "quiet" }, .{ .timeout_ms = 4000, .environ_map = &tool.environ });
    defer quiet.deinit(gpa);
    try std.testing.expect(now() - started < 2 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u8, 3), quiet.term.exited);
    try std.testing.expectEqualStrings("out\n", quiet.stdout);
    try std.testing.expectEqualStrings("err\n", quiet.stderr);
    // Nor does one that goes on writing to them.
    const noisy = try run(gpa, io, &.{ "tool", "noisy" }, .{ .timeout_ms = 4000, .overflow = .drop_oldest, .environ_map = &tool.environ });
    defer noisy.deinit(gpa);
    try std.testing.expect(now() - started < 3 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u8, 3), noisy.term.exited);
    try std.testing.expectEqualStrings("err\n", noisy.stderr);
    try tool.expectNothingLeft();
}

/// `std.testing.io`, except that a wait for output lasts until some comes: a
/// stream somebody still writes to never looks drained.
fn patientIo() std.Io {
    const Patient = struct {
        var vtable: std.Io.VTable = undefined;

        fn wait(userdata: ?*anyopaque, batch: *std.Io.Batch, _: std.Io.Timeout) std.Io.Batch.AwaitConcurrentError!void {
            return std.testing.io.vtable.batchAwaitConcurrent(userdata, batch, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
        }
    };
    Patient.vtable = std.testing.io.vtable.*;
    Patient.vtable.batchAwaitConcurrent = Patient.wait;
    return .{ .userdata = std.testing.io.userdata, .vtable = &Patient.vtable };
}

test "a gone child's pipes are read for so long and no longer, whoever goes on writing to them" {
    const gpa = std.testing.allocator;
    // What it leaves behind has some 10 MB to say, and then says it is done.
    var tool: StandIn = try .init("tool",
        \\{ i=0; while [ $i -lt 2000000 ]; do echo noise; i=$((i+1)); done; echo >"$STAND_IN/done"; } &
        \\echo $! >"$STAND_IN/left"; exit 3
    );
    defer tool.deinit();
    var buf: [16]u8 = undefined;
    defer {
        const left = std.mem.trim(u8, tool.read("left", &buf) catch "", "\n");
        if (std.fmt.parseInt(std.posix.pid_t, left, 10)) |pid| std.posix.kill(pid, .KILL) catch {} else |_| {}
    }
    var child = try spawn(std.testing.io, .{ .argv = &.{"tool"}, .environ_map = &tool.environ, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe });
    defer cleanup(&child, std.testing.io);
    const result = try collectWith(gpa, patientIo(), &child, .{ .limits = .{}, .stdout_limit = 1024, .overflow = .drop_oldest, .drain_ms = 20 });
    defer result.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 3), result.term.exited);
    try std.testing.expectEqualStrings("", try tool.read("done", &buf));
}

/// 1 MiB, past any pipe, to the streams named in `$1`, then a last line.
const flood_script =
    \\i=0
    \\while [ $i -lt 128 ]; do
    \\  case "$1" in *o*) printf '%08192d' 0 ;; esac
    \\  case "$1" in *e*) printf '%08192d' 0 >&2 ;; esac
    \\  i=$((i+1))
    \\done
    \\echo end >&2
    \\exit 4
;

test "a flood on either stream or both is drained to the child's exit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tool: StandIn = try .init("tool", flood_script);
    defer tool.deinit();
    const flood = 1024 * 1024;
    for ([_][]const u8{ "o", "e", "oe" }) |streams| {
        const all = try run(gpa, io, &.{ "tool", streams }, .{
            .stdout_limit = flood,
            .stderr_limit = flood + "end\n".len,
            .environ_map = &tool.environ,
        });
        defer all.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 4), all.term.exited);
        try std.testing.expectEqual(@as(usize, if (streams[0] == 'o') flood else 0), all.stdout.len);
        try std.testing.expectEqual(@as(usize, if (streams[streams.len - 1] == 'e') flood else 0) + "end\n".len, all.stderr.len);
        // The same run, for its last words only.
        const tail = try run(gpa, io, &.{ "tool", streams }, .{
            .stdout_limit = 0,
            .stderr_limit = 6,
            .overflow = .drop_oldest,
            .environ_map = &tool.environ,
        });
        defer tail.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 4), tail.term.exited);
        try std.testing.expectEqualStrings("", tail.stdout);
        try std.testing.expectEqualStrings(if (streams[streams.len - 1] == 'e') "00end\n" else "end\n", tail.stderr);
    }
    try tool.expectNothingLeft();
}

test "output is taken up to its limit, and one byte past it ends the run" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tool: StandIn = try .init("tool", "printf 12345; printf 123 >&2; exec 1>&- 2>&-; exec sleep \"$1\"");
    defer tool.deinit();
    const exact = try run(gpa, io, &.{ "tool", "0" }, .{ .stdout_limit = 5, .stderr_limit = 3, .environ_map = &tool.environ });
    defer exact.deinit(gpa);
    try std.testing.expectEqualStrings("12345", exact.stdout);
    try std.testing.expectEqualStrings("123", exact.stderr);
    // The child has 30 s left to run; the limit does not wait for it.
    const started = now();
    try std.testing.expectError(error.StreamTooLong, run(gpa, io, &.{ "tool", "30" }, .{ .stdout_limit = 4, .stderr_limit = 3, .environ_map = &tool.environ }));
    try std.testing.expectError(error.StreamTooLong, run(gpa, io, &.{ "tool", "30" }, .{ .stdout_limit = 5, .stderr_limit = 2, .environ_map = &tool.environ }));
    try std.testing.expect(now() - started < 2 * std.time.ns_per_s);
    // Nor is the output of a child that is gone by the time it is read cut
    // short to fit.
    var gone = try spawn(io, .{ .argv = &.{ "tool", "0" }, .environ_map = &tool.environ, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe });
    defer cleanup(&gone, io);
    try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    try std.testing.expectError(error.StreamTooLong, collect(gpa, io, &gone, 4, .within(5 * std.time.ns_per_s)));
    cleanup(&gone, io);
    try tool.expectNothingLeft();
}

/// `cat`, and a `Watch` that has it print: each look gives it another line to
/// repeat, and one more ends its input. A look finds no news itself.
const Prompted = struct {
    cat: std.process.Child,
    lines: usize,
    /// Each look lasts until its line is there and the time left is over.
    overstays: bool = false,

    /// `cat` has repeated one line when this returns: it is running.
    fn init(script: []const u8, lines: usize) !Prompted {
        const io = std.testing.io;
        var self: Prompted = .{ .lines = lines, .cat = try spawn(io, .{
            .argv = &.{ "/bin/sh", "-c", script },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        }) };
        errdefer cleanup(&self.cat, io);
        try self.cat.stdin.?.writeStreamingAll(io, "line\n");
        try self.awaitOutput();
        return self;
    }

    /// Wait until there is output to read, and leave it there.
    fn awaitOutput(self: *Prompted) !void {
        var fds = [_]std.posix.pollfd{
            .{ .fd = self.cat.stdout.?.handle, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = self.cat.stderr.?.handle, .events = std.posix.POLL.IN, .revents = 0 },
        };
        if (try std.posix.poll(&fds, 5000) == 0) return error.Timeout;
    }

    fn deinit(self: *Prompted) void {
        cleanup(&self.cat, std.testing.io);
    }

    fn collectIdle(self: *Prompted, idle_ms: u32, limits: Limits) !Output {
        return collectWith(std.testing.allocator, std.testing.io, &self.cat, .{
            .limits = limits,
            .idle_ms = idle_ms,
            .watch = .{ .context = self, .interval_ms = 20, .advanced = advanced },
            .stdout_limit = 1024,
        });
    }

    fn advanced(context: *anyopaque, left_ms: u32) error{ OutOfMemory, Canceled }!bool {
        const self: *Prompted = @ptrCast(@alignCast(context));
        const io = std.testing.io;
        const stdin = self.cat.stdin orelse return false;
        if (self.lines == 0) {
            stdin.close(io);
            self.cat.stdin = null;
            return false;
        }
        self.lines -= 1;
        stdin.writeStreamingAll(io, "line\n") catch return error.Canceled;
        if (self.overstays) {
            self.awaitOutput() catch return error.Canceled;
            try std.Io.sleep(io, .fromMilliseconds(left_ms + 5), .awake);
        }
        return false;
    }
};

test "output on either stream restarts the idle limit, but not the deadline" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "exec cat", "exec cat >&2" }) |script| {
        var prompted: Prompted = try .init(script, 10);
        defer prompted.deinit();
        const started = now();
        const slow = try prompted.collectIdle(200, .{});
        defer slow.deinit(gpa);
        try std.testing.expect(now() - started > 200 * std.time.ns_per_ms);
        try std.testing.expect(slow.succeeded());
        try std.testing.expectEqual(11 * "line\n".len, slow.stdout.len + slow.stderr.len);
    }
    var endless: Prompted = try .init("exec cat", std.math.maxInt(usize));
    defer endless.deinit();
    try std.testing.expectError(error.Timeout, endless.collectIdle(200, .within(100 * std.time.ns_per_ms)));
}

test "output that came during a look is read before the child is called stalled" {
    var prompted: Prompted = try .init("exec cat", 1);
    defer prompted.deinit();
    prompted.overstays = true;
    const result = try prompted.collectIdle(200, .{});
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.succeeded());
    try std.testing.expectEqualStrings("line\nline\n", result.stdout);
}

/// A `Watch` that finds news for its first `news` looks.
const TestWatch = struct {
    news: usize,
    looks: usize = 0,
    least_left_ms: u32 = std.math.maxInt(u32),
    interrupted: std.atomic.Value(bool) = .init(false),
    interrupts_at: usize = std.math.maxInt(usize),

    fn watch(self: *TestWatch) Watch {
        return .{ .context = self, .interval_ms = 10, .advanced = advanced };
    }

    fn advanced(context: *anyopaque, left_ms: u32) error{ OutOfMemory, Canceled }!bool {
        const self: *TestWatch = @ptrCast(@alignCast(context));
        self.looks += 1;
        self.least_left_ms = @min(self.least_left_ms, left_ms);
        if (self.looks == self.interrupts_at) self.interrupted.store(true, .release);
        return self.looks <= self.news;
    }
};

test "a silent child lasts as long as its watch finds news" {
    const gpa = std.testing.allocator;
    var tool: StandIn = try .init("tool", "exec sleep 0.25");
    defer tool.deinit();
    var busy: TestWatch = .{ .news = std.math.maxInt(usize) };
    const started = now();
    const done = try run(gpa, std.testing.io, &.{"tool"}, .{ .timeout_ms = null, .idle_ms = 100, .watch = busy.watch(), .environ_map = &tool.environ });
    defer done.deinit(gpa);
    try std.testing.expect(done.succeeded());
    // Past two idle limits, to its exit.
    try std.testing.expect(now() - started >= 2 * 100 * std.time.ns_per_ms);
    try tool.expectNothingLeft();
}

test "a silent child is stalled once its watch finds no more news, its streams open or closed" {
    var tool: StandIn = try .init("tool", "[ $1 != closed ] || exec 1>&- 2>&-; exec sleep 30");
    defer tool.deinit();
    for ([_][]const u8{ "open", "closed" }) |streams| {
        var watched: TestWatch = .{ .news = 5 };
        const started = now();
        try std.testing.expectError(error.Stalled, run(std.testing.allocator, std.testing.io, &.{ "tool", streams }, .{
            .timeout_ms = null,
            .idle_ms = 100,
            .watch = watched.watch(),
            .environ_map = &tool.environ,
        }));
        // Five looks 10 ms apart, then 100 ms in which the rest found nothing.
        try std.testing.expect(now() - started >= 150 * std.time.ns_per_ms);
        try std.testing.expect(watched.looks > 5);
        try std.testing.expect(watched.least_left_ms >= 1 and watched.least_left_ms < 100);
    }
    try tool.expectNothingLeft();
}

test "a silent child is ended by an interrupt at once" {
    var tool: StandIn = try .init("tool", "exec sleep 30");
    defer tool.deinit();
    var interrupting: TestWatch = .{ .news = 0, .interrupts_at = 3 };
    try std.testing.expectError(error.Interrupted, run(std.testing.allocator, std.testing.io, &.{"tool"}, .{
        .interrupted = &interrupting.interrupted,
        .watch = interrupting.watch(),
        .environ_map = &tool.environ,
    }));
    try std.testing.expectEqual(@as(usize, 3), interrupting.looks);
    try tool.expectNothingLeft();
}

fn captureFlood(gpa: std.mem.Allocator, tool: *StandIn) !void {
    const result = try run(gpa, std.testing.io, &.{"tool"}, .{ .timeout_ms = 2000, .stdout_limit = 200_000, .environ_map = &tool.environ });
    defer result.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 200_000), result.stdout.len);
    try std.testing.expectEqual(@as(usize, 1024), result.stderr.len);
}

test "running out of memory for output is not the child running out of time" {
    const failing_allocator = @import("failing_allocator.zig");
    // More than a pipe holds: unread, the child is still writing when its
    // time is up.
    var tool: StandIn = try .init("tool", "printf '%01024d' 0 >&2; printf '%0200000d' 0");
    defer tool.deinit();
    try failing_allocator.checkEach(captureFlood, .{&tool});
    try tool.expectNothingLeft();
}

test "a cancelled task still ends and reaps its child" {
    const io = std.testing.io;
    var tool: StandIn = try .init("tool", "trap '' TERM; echo >\"$STAND_IN/ready\"; exec sleep 30");
    defer tool.deinit();
    const Task = struct {
        fn ended(child: *std.process.Child) bool {
            // Asked to end its child, and cancelled while it waits for that.
            end(child, std.testing.io, 100) catch return false;
            return true;
        }
    };
    var child = try spawn(io, .{ .argv = &.{"tool"}, .environ_map = &tool.environ, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe });
    defer cleanup(&child, io);
    const ready: Limits = .within(5 * std.time.ns_per_s);
    var buf: [8]u8 = undefined;
    while ((try tool.read("ready", &buf)).len == 0) {
        try ready.check();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    var task = try io.concurrent(Task.ended, .{&child});
    try std.testing.expect(task.cancel(io));
    try tool.expectNothingLeft();
}

test "a command that ran out of time is named without what a device put in it" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("adb -s bad?[2Jserial shell uname -m", commandLine(&buf, &.{ "adb", "-s", "bad\x1b[2Jserial", "shell", "uname", "-m" }));
    try std.testing.expectEqualStrings("tool", commandLine(&buf, &.{"tool"}));
    // As much as fits, and no more, which shows.
    const long: [300]u8 = @splat('x');
    try std.testing.expectEqual(@as(usize, 256), commandLine(&buf, &.{ "tool", &long }).len);
    try std.testing.expectEqualStrings("tool xxx", commandLine(buf[0..12], &.{ "tool", "xxx" }));
    try std.testing.expectEqualStrings("tool xxx ...", commandLine(buf[0..12], &.{ "tool", "xxxx" }));
    try std.testing.expectEqualStrings("tool xx ...", commandLine(buf[0..12], &.{ "tool", "xx°C" }));
    var line_buf: [512]u8 = undefined;
    var line: std.Io.Writer = .fixed(&line_buf);
    try writeTimeout(&line, &.{ "adb", "devices", "-l" }, query_timeout_ms);
    try std.testing.expectEqualStrings("zzzbench: `adb devices -l` did not answer within 10 s\n", line.buffered());
}

test "100 bad executable launches leave no owned zombies or descriptors" {
    const stand_in = @import("stand_in.zig");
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
    const baseline = try stand_in.openDescriptors();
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
        try stand_in.expectReaped(pid);
    }
    try std.testing.expectEqual(baseline, try stand_in.openDescriptors());
}
