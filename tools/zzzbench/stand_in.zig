//! A stand-in for a program the bench finds on `PATH`: a shell script in a
//! directory of its own, for tests of what the bench makes of a tool or
//! device that hangs, floods or fails, and of what is left behind afterwards.

const std = @import("std");
const net = @import("net_compat");

const process = @import("process.zig");
const tty = @import("tty.zig");

const io = std.testing.io;
const gpa = std.testing.allocator;

/// Before the script: every launch leaves its pid and its arguments behind,
/// but for the one in `StandIn.init`.
const prologue =
    \\#!/bin/sh
    \\[ -n "$STAND_IN" ] || exit 0
    \\echo $$ >>"$STAND_IN/pids"
    \\echo "$*" >>"$STAND_IN/calls"
    \\
;

pub const StandIn = struct {
    tmp: std.testing.TmpDir,
    /// The directory it is in, and `$STAND_IN` to the script, which keeps
    /// what it remembers between launches there.
    dir: [:0]u8,
    /// `PATH` with that directory first.
    environ: std.process.Environ.Map,
    /// Descriptors open before anything was launched.
    descriptors: usize,

    pub fn init(name: []const u8, script: []const u8) !StandIn {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const file = try tmp.dir.createFile(io, name, .{ .permissions = .fromMode(0o700) });
        {
            defer file.close(io);
            try file.writeStreamingAll(io, prologue);
            try file.writeStreamingAll(io, script);
        }
        const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(dir);
        const path = try std.fmt.allocPrint(gpa, "{s}:/usr/bin:/bin", .{dir});
        defer gpa.free(path);
        var environ: std.process.Environ.Map = .init(gpa);
        errdefer environ.deinit();
        try environ.put("PATH", path);
        // Launched once ahead of the test: Io opens descriptors of its own at
        // its first launch, and a system may stop to check a new program at
        // that program's first, which a test's short limits do not allow for.
        const first = try process.capture(gpa, io, &.{name}, 5000, &environ);
        defer first.deinit(gpa);
        try std.testing.expect(first.succeeded());
        try environ.put("STAND_IN", dir);
        return .{ .tmp = tmp, .dir = dir, .environ = environ, .descriptors = try openDescriptors() };
    }

    pub fn deinit(self: *StandIn) void {
        self.environ.deinit();
        gpa.free(self.dir);
        self.tmp.cleanup();
    }

    /// A file the script wrote in its directory, read into `buf`; "" when there
    /// is none.
    pub fn read(self: *StandIn, name: []const u8, buf: []u8) ![]const u8 {
        return self.tmp.dir.readFile(io, name, buf) catch |err| switch (err) {
            error.FileNotFound => "",
            else => err,
        };
    }

    /// How many launches had `argument` among their arguments.
    pub fn calls(self: *StandIn, argument: []const u8) !usize {
        var buf: [32 * 1024]u8 = undefined;
        var lines = std.mem.tokenizeScalar(u8, try self.read("calls", &buf), '\n');
        var count: usize = 0;
        while (lines.next()) |line| count += @intFromBool(std.mem.indexOf(u8, line, argument) != null);
        return count;
    }

    /// Every launch has been reaped, and no descriptor of one is still open.
    /// One ended before its script began left no pid to ask about.
    pub fn expectNothingLeft(self: *StandIn) !void {
        var buf: [32 * 1024]u8 = undefined;
        var pids = std.mem.tokenizeScalar(u8, try self.read("pids", &buf), '\n');
        while (pids.next()) |pid| try expectReaped(try std.fmt.parseInt(std.posix.pid_t, pid, 10));
        try std.testing.expectEqual(self.descriptors, try openDescriptors());
    }
};

/// `keep` stands in for `process.reportTimeout`, and keeps what that would
/// have said, for the one test that is running.
pub const TimeoutReport = struct {
    /// How many there have been since the last `take`.
    pub var count: usize = 0;
    var buf: [512]u8 = undefined;
    var len: usize = 0;

    pub fn keep(argv: []const []const u8, timeout_ms: u32) void {
        var line: std.Io.Writer = .fixed(&buf);
        process.writeTimeout(&line, argv, timeout_ms) catch {};
        len = line.end;
        count += 1;
    }

    /// The last line kept, and only once; "" when there is none. Valid until
    /// the next is.
    pub fn take() []const u8 {
        defer {
            len = 0;
            count = 0;
        }
        return buf[0..len];
    }
};

/// What is said on stderr from `begin` until `take`, whoever says it: the
/// descriptor itself leads to a file for that long. The bench's diagnostics
/// are otherwise off in tests.
pub const Stderr = struct {
    tmp: std.testing.TmpDir,
    file: std.Io.File,
    /// The real stderr, until it is put back.
    original: ?std.c.fd_t,
    buf: [16 * 1024]u8 = undefined,

    pub fn begin() !Stderr {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const file = try tmp.dir.createFile(io, "stderr", .{ .read = true });
        errdefer file.close(io);
        const original = std.c.dup(std.posix.STDERR_FILENO);
        if (original < 0) return error.StderrNotRedirected;
        errdefer _ = std.c.close(original);
        if (std.c.dup2(file.handle, std.posix.STDERR_FILENO) < 0) return error.StderrNotRedirected;
        tty.diagnostics_in_tests = true;
        return .{ .tmp = tmp, .file = file, .original = original };
    }

    pub fn deinit(self: *Stderr) void {
        self.restore();
        self.file.close(io);
        self.tmp.cleanup();
    }

    /// Puts the real stderr back, for a failed expectation to be read there,
    /// and returns what was said instead. Valid until `deinit`.
    pub fn take(self: *Stderr) ![]const u8 {
        self.restore();
        return self.buf[0..try self.file.readPositionalAll(io, &self.buf, 0)];
    }

    fn restore(self: *Stderr) void {
        const original = self.original orelse return;
        self.original = null;
        tty.diagnostics_in_tests = false;
        _ = std.c.dup2(original, std.posix.STDERR_FILENO);
        _ = std.c.close(original);
    }
};

/// A probe at a Unix socket, which answers when a thread runs `serve`.
pub const Probe = struct {
    tmp: std.testing.TmpDir,
    /// Relative, so that it fits a socket address wherever the checkout is.
    endpoint: []u8,
    listener: net.fd_t,
    /// What it says to whoever connects before it ends its side. Borrowed.
    greeting: []const u8 = "",
    /// The probe closes this descriptor first, once somebody has connected.
    hangs_up: ?net.fd_t = null,
    failure: ?anyerror = null,
    received_buf: [256]u8 = undefined,
    received_len: usize = 0,

    pub fn init() !Probe {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const endpoint = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/probe.sock", .{tmp.sub_path});
        errdefer gpa.free(endpoint);
        const listener = try net.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
        errdefer net.close(listener);
        const address = try net.Address.initUnix(endpoint);
        try net.bind(listener, address.ptr(), address.len());
        try net.listen(listener, 4);
        return .{ .tmp = tmp, .endpoint = endpoint, .listener = listener };
    }

    pub fn deinit(self: *Probe) void {
        net.close(self.listener);
        gpa.free(self.endpoint);
        self.tmp.cleanup();
    }

    /// What the last connection sent. Valid until the next `serve`.
    pub fn received(self: *const Probe) []const u8 {
        return self.received_buf[0..self.received_len];
    }

    /// Takes one connection and reads it to its end.
    pub fn serve(self: *Probe) void {
        self.received_len = 0;
        self.failure = if (self.serveOne()) |_| null else |err| err;
    }

    fn serveOne(self: *Probe) !void {
        var pending = [_]std.posix.pollfd{.{ .fd = self.listener, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&pending, 10_000) == 0) return error.NobodyConnected;
        const fd = try net.accept(self.listener, null, null, 0);
        defer net.close(fd);
        if (self.hangs_up) |other| net.close(other);
        self.hangs_up = null;
        if (try net.write(fd, self.greeting) != self.greeting.len) return error.ShortWrite;
        if (std.c.shutdown(fd, std.posix.SHUT.WR) != 0) return error.NotShutDown;
        while (self.received_len < self.received_buf.len) {
            const n = try std.posix.read(fd, self.received_buf[self.received_len..]);
            if (n == 0) return;
            self.received_len += n;
        }
        return error.ReceivedTooMuch;
    }
};

/// `pid` was this process's child and is no longer: neither running nor a
/// zombie.
pub fn expectReaped(pid: std.posix.pid_t) !void {
    var status: c_int = 0;
    const rc = std.c.waitpid(pid, &status, std.c.W.NOHANG);
    try std.testing.expectEqual(@as(c_int, -1), rc);
    try std.testing.expectEqual(std.posix.E.CHILD, std.posix.errno(rc));
}

pub fn openDescriptors() !usize {
    var dir = try std.Io.Dir.openDirAbsolute(io, if (@import("builtin").os.tag == .linux) "/proc/self/fd" else "/dev/fd", .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(io)) |_| count += 1;
    return count;
}
