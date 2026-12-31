//! A stand-in for a program the bench finds on `PATH`: a shell script in a
//! directory of its own, for tests of what the bench makes of a tool or
//! device that hangs, floods or fails, and of what is left behind afterwards.

const builtin = @import("builtin");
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
    /// It keeps its side open instead, for as long as whoever connected does.
    stays: bool = false,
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

    /// Listen on a port of this computer's instead of at `endpoint`, as a
    /// probe that is reached by a host name does. Returns the port.
    pub fn listenOnTcp(self: *Probe) !u16 {
        const listener = try net.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
        errdefer net.close(listener);
        const any: net.Address = .initIp4(.{ 127, 0, 0, 1 }, 0);
        try net.bind(listener, any.ptr(), any.len());
        try net.listen(listener, 4);
        var bound: std.posix.sockaddr.in = undefined;
        var len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.in);
        if (std.c.getsockname(listener, @ptrCast(&bound), &len) != 0) return error.GetSockNameFailed;
        net.close(self.listener);
        self.listener = listener;
        return std.mem.bigToNative(u16, bound.port);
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
        if (!self.stays and std.c.shutdown(fd, std.posix.SHUT.WR) != 0) return error.NotShutDown;
        while (self.received_len < self.received_buf.len) {
            const n = try std.posix.read(fd, self.received_buf[self.received_len..]);
            if (n == 0) return;
            self.received_len += n;
        }
        return error.ReceivedTooMuch;
    }
};

/// A terminal for one test, which has the far end of it: it reads there what a
/// program draws, however slow the machine is.
pub const Terminal = struct {
    far: std.c.fd_t,
    /// The program's end. The test keeps it open too, so that what was written
    /// last can be read, and the mode asked for, once the program is gone.
    near: std.c.fd_t,
    /// The path of the program's end, for `fill`.
    path: [128]u8,
    /// The mode it began in.
    mode: std.posix.termios,
    /// All that has been read. `finish` and `readRest` read what is left.
    drawn: std.Io.Writer.Allocating,
    /// The test's own streams while it is on the terminal itself (`attach`).
    streams: ?[3]std.c.fd_t = null,
    /// Whether it takes no output (`hold`).
    held: bool = false,

    /// The signals that end a program unless it ignores them.
    pub const ending_signals = [_]std.posix.SIG{ .TERM, .HUP, .INT, .QUIT };

    /// What ends a frame of every screen: nothing of the last is left below it.
    pub const frame_end = "\x1b[J";

    const limit_ns = 10 * std.time.ns_per_s;

    extern "c" fn openpty(far: *std.c.fd_t, near: *std.c.fd_t, name: ?[*]u8, mode: ?*const std.posix.termios, size: ?*const std.posix.winsize) c_int;

    pub fn init() !Terminal {
        var far: std.c.fd_t = undefined;
        var near: std.c.fd_t = undefined;
        const size: std.posix.winsize = .{ .col = 100, .row = 40, .xpixel = 0, .ypixel = 0 };
        var path: [128]u8 = @splat(0);
        if (openpty(&far, &near, &path, null, &size) != 0) return error.NoTerminal;
        errdefer for ([_]std.c.fd_t{ far, near }) |fd| net.close(fd);
        // No other program may hold either end open.
        for ([_]std.c.fd_t{ far, near }) |fd| if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) != 0) return error.NoTerminal;
        return .{ .far = far, .near = near, .path = path, .mode = try std.posix.tcgetattr(near), .drawn = .init(gpa) };
    }

    pub fn deinit(self: *Terminal) void {
        self.detach();
        self.drawn.deinit();
        for ([_]std.c.fd_t{ self.far, self.near }) |fd| net.close(fd);
    }

    /// Puts the test itself on it until `detach`, with what the bench says on
    /// stderr. The streams it has otherwise are the test runner's, which waits
    /// for the test meanwhile.
    pub fn attach(self: *Terminal) !void {
        var streams: [3]std.c.fd_t = undefined;
        for (&streams, 0..) |*own, fd| {
            own.* = std.c.dup(@intCast(fd));
            if (own.* < 0) return error.NotAttached;
        }
        self.streams = streams;
        for (0..streams.len) |fd| if (std.c.dup2(self.near, @intCast(fd)) < 0) return error.NotAttached;
        tty.diagnostics_in_tests = true;
    }

    pub fn detach(self: *Terminal) void {
        const streams = self.streams orelse return;
        self.streams = null;
        tty.diagnostics_in_tests = false;
        for (streams, 0..) |own, fd| {
            _ = std.c.dup2(own, @intCast(fd));
            net.close(own);
        }
    }

    /// Starts `argv` on it. The caller ends it with `process.cleanup`.
    pub fn start(self: *Terminal, argv: []const []const u8, environ: *const std.process.Environ.Map, stderr: enum { terminal, pipe }) !std.process.Child {
        // A signal ignored here would be ignored there, and a run of the tests
        // in the background may ignore some. One of the signals leaves a core.
        const default: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
        var before: [ending_signals.len]std.posix.Sigaction = undefined;
        for (ending_signals, &before) |signal, *action| std.posix.sigaction(signal, &default, action);
        defer for (ending_signals, &before) |signal, *action| std.posix.sigaction(signal, action, null);
        const launched = try std.mem.concat(gpa, []const u8, &.{ &.{ "/bin/sh", "-c", "ulimit -c 0; exec \"$0\" \"$@\"" }, argv });
        defer gpa.free(launched);
        const near: std.Io.File = .{ .handle = self.near, .flags = .{ .nonblocking = false } };
        return process.spawn(io, .{
            .argv = launched,
            .environ_map = environ,
            .stdin = .{ .file = near },
            .stdout = .{ .file = near },
            .stderr = switch (stderr) {
                .terminal => .{ .file = near },
                .pipe => .pipe,
            },
        });
    }

    /// What a user does with the window. The program is sent no signal: this is
    /// not the terminal that controls it.
    pub fn resize(self: *Terminal, cols: u16, rows: u16) !void {
        const size: std.posix.winsize = .{ .col = cols, .row = rows, .xpixel = 0, .ypixel = 0 };
        if (ioctl(self.far, set_size, &size) != 0) return error.NotResized;
    }

    /// `TIOCSWINSZ`, which std does not have for macOS. It does not fit the
    /// signed type std gives a request either.
    const set_size: c_ulong = if (builtin.os.tag.isDarwin()) 0x80087467 else std.c.T.IOCSWINSZ;
    extern "c" fn ioctl(fd: std.c.fd_t, request: c_ulong, ...) c_int;

    /// Takes no output until `release`, as while its user holds it. Whoever writes
    /// to it waits, the test too.
    ///
    /// Elsewhere than on Linux a held terminal still takes some output, and any key
    /// may release it. There it is one that is full and that nobody reads.
    pub fn hold(self: *Terminal) !void {
        if (holds_by_flow) {
            if (tcflow(self.near, tcooff) != 0) return error.NotHeld;
        } else try self.fill();
        self.held = true;
    }

    pub fn release(self: *Terminal) !void {
        if (holds_by_flow and tcflow(self.near, tcoon) != 0) return error.NotReleased;
        self.held = false;
    }

    const holds_by_flow = builtin.os.tag == .linux;
    /// Linux's `TCOOFF` and `TCOON`, which std does not have.
    const tcooff = 0;
    const tcoon = 1;
    extern "c" fn tcflow(fd: std.c.fd_t, action: c_int) c_int;

    /// Writes blanks until it takes no more. Through a descriptor of its own: not to
    /// wait is a flag that all who share one have.
    fn fill(self: *Terminal) !void {
        const fd = std.c.open(@ptrCast(&self.path), .{ .ACCMODE = .WRONLY, .NOCTTY = true, .NONBLOCK = true, .CLOEXEC = true });
        if (fd < 0) return error.NotHeld;
        defer net.close(fd);
        const blanks: [64]u8 = @splat(' ');
        while (std.c.write(fd, &blanks, blanks.len) > 0) {}
        if (std.c.errno(@as(c_int, -1)) != .AGAIN) return error.NotHeld;
    }

    /// Types `bytes`, which arrive in one read.
    pub fn press(self: *Terminal, bytes: []const u8) !void {
        if (try net.write(self.far, bytes) != bytes.len) return error.ShortWrite;
    }

    /// Reads until `text` has been drawn.
    pub fn waitFor(self: *Terminal, text: []const u8) !void {
        const limits: process.Limits = .within(limit_ns);
        while (std.mem.indexOf(u8, self.drawn.written(), text) == null) {
            try limits.check();
            _ = try self.read(100);
        }
    }

    /// Reads until `child` has ended, and then all that is left. How it ended.
    ///
    /// On a terminal that is held it has to end all the same, with the first mode
    /// back, though it is told of a new size the whole time. Then it is released.
    pub fn finish(self: *Terminal, child: *std.process.Child) !std.process.Child.Term {
        const limits: process.Limits = .within(limit_ns);
        const term = while (true) {
            if (try process.poll(child)) |term| break term;
            try limits.check();
            if (self.held) try std.posix.kill(child.id.?, .WINCH);
            _ = try self.read(5);
        };
        if (self.held) {
            try std.testing.expectEqual(self.mode, try self.modeNow());
            try self.release();
        }
        try self.readRest();
        return term;
    }

    /// Waits until it has its first mode back.
    pub fn waitForFirstMode(self: *Terminal) !void {
        const limits: process.Limits = .within(limit_ns);
        while (!std.meta.eql(self.mode, try self.modeNow())) {
            try limits.check();
            _ = try self.read(5);
        }
    }

    fn modeNow(self: *Terminal) !std.posix.termios {
        var mode = try std.posix.tcgetattr(self.near);
        // macOS sets it when line editing comes back, until the next read.
        mode.lflag.PENDIN = self.mode.lflag.PENDIN;
        return mode;
    }

    /// Reads all that has been written.
    pub fn readRest(self: *Terminal) !void {
        while (try self.read(0)) {}
        // Some may still be on its way. This comes after it.
        const mark = "<nothing follows>";
        if (try net.write(self.near, mark) != mark.len) return error.ShortWrite;
        try self.waitFor(mark);
        self.drawn.shrinkRetainingCapacity(self.drawn.written().len - mark.len);
    }

    /// The screen was entered `count` times and left as often, the last time
    /// with nothing drawn after it, and the terminal has its first mode back.
    /// Returns what was written to it since.
    pub fn expectLeft(self: *Terminal, count: usize) ![]const u8 {
        const drawn = self.drawn.written();
        try std.testing.expectEqual(count, std.mem.count(u8, drawn, "\x1b[?1049h"));
        try std.testing.expectEqual(count, std.mem.count(u8, drawn, "\x1b[?1049l"));
        const left = std.mem.lastIndexOf(u8, drawn, "\x1b[?1049l").?;
        try std.testing.expect(left > std.mem.lastIndexOf(u8, drawn, "\x1b[?1049h").?);
        try std.testing.expectEqual(self.mode, try self.modeNow());
        return drawn[left + "\x1b[?1049l".len ..];
    }

    /// Waits for something to read, and reads it. False when nothing came.
    fn read(self: *Terminal, wait_ms: i32) !bool {
        if (self.held and !holds_by_flow) {
            _ = std.c.poll(&.{}, 0, wait_ms);
            return false;
        }
        var pending = [_]std.posix.pollfd{.{ .fd = self.far, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&pending, wait_ms) == 0) return false;
        var buf: [4096]u8 = undefined;
        try self.drawn.writer.writeAll(buf[0..try std.posix.read(self.far, &buf)]);
        return true;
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
