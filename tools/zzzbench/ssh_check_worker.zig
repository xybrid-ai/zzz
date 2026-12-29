//! Disposable driver using the same connection, heartbeat and request path as
//! the bench. Its parent remains able to observe a stopped or killed worker.
const std = @import("std");
const net = @import("net_compat");
const proto = @import("proto");
const transport = @import("ssh_transport.zig");
const process = @import("process.zig");
const wire = @import("wire.zig");
const exec = @import("exec_client.zig");
const stop = @import("ssh_check_stop.zig");

pub const flag = "--internal-ssh-check-worker";

/// What a case runs on the host. Tag names are the wire form: the worker's
/// argv, the case directory's `mode` file, and the child fixture's argument.
pub const Mode = enum {
    quiet,
    engine,
    bad_dir,
    bad_format,
    ignore,
    fork,
    flood,
    startup,
    startup_fork,
    deadline,

    /// The probe has to refuse the exec, so no fixture runs.
    pub fn rejected(self: Mode) bool {
        return self == .bad_dir or self == .bad_format;
    }

    /// The case leaves before the probe's Hello, while the probe is still
    /// checking its engine's identity.
    fn beforeHello(self: Mode) bool {
        return self == .startup or self == .startup_fork;
    }
};

/// The parent's one-byte commands on the worker's stdin.
pub const Command = enum(u8) {
    close = 'c',
    kill_ssh = 'k',
    stop_ssh = 't',
    slow = 's',
    blocked = 'b',
    healthy = 'h',
};

/// The exec timeout of a `deadline` case, which its bound is measured from.
pub const exec_deadline_ms: u32 = 1000;
const request_deadline_ms: u32 = 5000;
/// Startup can be inside a bounded Hello or exec wait when interrupted. Let
/// that wait return and its supervisor reap SSH before killing the worker.
pub const startup_cleanup_ms: u32 = @intCast(@divTrunc(
    @max(transport.hello_timeout_ns, @as(i128, request_deadline_ms) * std.time.ns_per_ms) + transport.shutdown_wait_ns + std.time.ns_per_s,
    std.time.ns_per_ms,
));

/// `args` is the parent's resolved ssh, then HOST DIR MODE.
pub fn run(gpa: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    if (args.len != 4) return error.BadWorkerArguments;
    const mode = std.meta.stringToEnum(Mode, args[3]) orelse return error.BadWorkerArguments;
    // Validated once by the parent, so every session of a check runs the same
    // executable and no worker validates it again.
    transport.setClient(.{ .path = args[0], .failure = null });
    stop.install();
    const endpoint = try std.fmt.allocPrint(gpa, "{s}{s}:{s}", .{ transport.prefix, args[1], args[2] });
    defer gpa.free(endpoint);
    const session = try Session.open(gpa, io, endpoint, args[2], mode);
    defer session.close();
    try line(io, "ready {d} {d} {d}\n", .{ session.caps, session.handle.pid, session.request_ns });
    try serve(io, session, mode);
}

const Session = struct {
    fd: net.fd_t,
    handle: transport.DiagnosticHandle,
    caps: u8 = 0,
    /// When the case's work was asked for: the connect for a startup case,
    /// else the exec or engine request.
    request_ns: i128,

    /// Connected, its workload started and its first heartbeat queued, so
    /// every fault the parent injects meets an armed, running session.
    fn open(gpa: std.mem.Allocator, io: std.Io, endpoint: []const u8, dir: []const u8, mode: Mode) !Session {
        var hello_buf: [@sizeOf(proto.Hello)]u8 align(@alignOf(proto.Hello)) = undefined;
        const connected_ns = process.now();
        const fd = if (mode.beforeHello()) try transport.connect(endpoint) else try wire.connectAndReadHello(endpoint, &hello_buf);
        errdefer {
            net.close(fd);
            transport.shutdownAll(transport.shutdown_wait_ns);
        }
        var session: Session = .{ .fd = fd, .handle = try transport.diagnosticHandle(fd), .request_ns = connected_ns };
        try stop.check();
        if (mode.beforeHello()) return session;
        const hello: *const proto.Hello = @ptrCast(&hello_buf);
        if (hello.platform != proto.platform_linux) return error.UnsupportedProbePlatform;
        if (hello.capabilities & proto.capability_heartbeat == 0) return error.HeartbeatUnsupported;
        if (!exec.available(hello)) return error.ExecUnsupported;
        session.caps = hello.capabilities;
        session.request_ns = process.now();
        try start(gpa, fd, dir, mode);
        try stop.check();
        const limit = process.now() + 2 * std.time.ns_per_s;
        while ((transport.diagnosticHeartbeat(session.handle) orelse 0) == 0) {
            try stop.check();
            if (process.now() >= limit) return error.HeartbeatNotSent;
            try std.Io.sleep(io, .fromMilliseconds(10), .awake);
        }
        return session;
    }

    /// A stopped ssh is continued first, so it can hear its input end.
    fn close(self: Session) void {
        transport.signalSsh(self.handle, .CONT) catch {};
        net.close(self.fd);
        transport.shutdownAll(transport.shutdown_wait_ns);
    }
};

/// Until `close`, end of input, the session's end, or the 45 s fallback:
/// carry out the parent's commands and read the probe's output at the pace
/// the case asks for.
fn serve(io: std.Io, session: Session, mode: Mode) !void {
    try net.setNonBlocking(std.posix.STDIN_FILENO);
    var pace: enum { drain, slow, hold } = if (mode == .deadline) .hold else .drain;
    var next_read = process.now();
    const deadline = process.now() + 45 * std.time.ns_per_s;
    while (process.now() < deadline) {
        try stop.check();
        const reading = pace == .drain or (pace == .slow and process.now() >= next_read);
        var pfds = [_]std.posix.pollfd{
            .{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = if (reading) session.fd else -1, .events = std.posix.POLL.IN, .revents = 0 },
        };
        _ = try std.posix.poll(&pfds, 25);
        if (pfds[0].revents != 0) {
            var byte: [1]u8 = undefined;
            if (try std.posix.read(std.posix.STDIN_FILENO, &byte) == 0) return;
            const command = std.enums.fromInt(Command, byte[0]) orelse return error.BadWorkerCommand;
            switch (command) {
                .close => return,
                .slow, .blocked => {
                    transport.armHeartbeat(session.fd, 0);
                    pace = if (command == .slow) .slow else .hold;
                    // Let a heartbeat already queued before the pause finish.
                    try std.Io.sleep(io, .fromMilliseconds(150), .awake);
                },
                .healthy => pace = .hold,
                .kill_ssh => try transport.signalSsh(session.handle, .KILL),
                .stop_ssh => try transport.signalSsh(session.handle, .STOP),
            }
            try line(io, "ack {d}\n", .{transport.diagnosticHeartbeat(session.handle) orelse 0});
        }
        if (pfds[1].revents != 0) {
            var bytes: [4096]u8 = undefined;
            const n = std.posix.read(session.fd, &bytes) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => return err,
            };
            if (n == 0) return;
            if (pace == .slow) next_read = process.now() + 4 * std.time.ns_per_s;
        }
    }
}

/// One line of what the worker tells the check that started it. Its stdout is
/// that protocol, not a terminal, so nothing here goes through `tty`.
fn line(io: std.Io, comptime fmt: []const u8, values: anytype) !void {
    var buf: [200]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.bufPrint(&buf, fmt, values));
}

pub fn reportError(io: std.Io, err: anyerror) void {
    line(io, "error {s} {s}\n", .{ @errorName(err), if (transport.sessionsEnded() and !process.cleanup_unverified.load(.acquire)) "clean" else "unverified" }) catch {};
}

/// The case's workload: the engine through a RunSpec, a fixture child, or an
/// exec the probe has to refuse.
fn start(gpa: std.mem.Allocator, fd: net.fd_t, dir: []const u8, mode: Mode) !void {
    if (mode == .engine) {
        const model = try std.fmt.allocPrint(gpa, "{s}/fake.gguf", .{dir});
        defer gpa.free(model);
        return wire.sendRunSpec(fd, .{ .model = model, .run_now = true });
    }
    const program = switch (mode) {
        .bad_dir => "pids",
        .bad_format => "bad-exec",
        else => "child",
    };
    const bin = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, program });
    defer gpa.free(bin);
    const args = [_][]const u8{ bin, switch (mode) {
        .deadline => "flood",
        .flood => "flood-gated",
        else => @tagName(mode),
    } };
    const opts: exec.Options = .{
        .run_id = 1,
        .argv = &args,
        .timeout_ms = if (mode == .deadline) exec_deadline_ms else 60_000,
        .client_deadline_ms = request_deadline_ms,
    };
    // This is the session's only framed exec read. After acceptance
    // serve() drains and discards the byte stream until disconnect.
    var connection: exec.Connection = .{ .fd = fd };
    if (mode.rejected()) {
        const result = try exec.run(&connection, opts, exec.discard);
        if (result.reason == .busy) return error.DeviceBusy;
        if (result.succeeded()) return error.InvalidExecutableAccepted;
        return;
    }
    try exec.sendRequest(&connection, opts);
    const outcome = try exec.awaitAccepted(&connection, opts);
    if (outcome.kind == .accepted) return;
    return if (outcome.reason == .busy) error.DeviceBusy else error.ExecNotAccepted;
}
