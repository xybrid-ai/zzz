//! `ssh:HOST:DIR` endpoints: a Linux probe over an SSH session.
//!
//! The probe runs as `DIR/zzzprobe --stdio`, inside `ssh -T HOST`, whose
//! stdin and stdout are one end of a socketpair. The bench keeps the other
//! end, so every wire path — Hello, telemetry, RunSpec, exec frames — runs
//! over it unchanged.
//!
//! Why a session rather than a forwarded port: the probe executes commands
//! (`--allow-exec`) and authenticates no client. SSH authenticates the
//! session; nothing listens on either machine for another local process to
//! reach; and the remote probe lives exactly as long as this connection.
//! Closing our end is end-of-input to ssh and then to the probe, and both
//! exit. Each session has a supervisor thread (`Supervisor`) that owns the
//! ssh child — its only waiter and the only writer of its input — so no
//! close site in the bench needs to know which kind of endpoint it held.
//!
//! The supervisor also stands in for the bench while the session lasts. A
//! bench that vanishes without closing anything — a laptop asleep, a
//! dropped network, a stopped process — would otherwise leave its run going
//! on the host until TCP gave up, minutes later. Once the probe's Hello
//! offers it, the supervisor sends heartbeats between the bench's frames
//! (`armHeartbeat`), and a probe that stops hearing them ends the session.
//! An ssh that will not leave once its input has ended is sent SIGTERM,
//! then SIGKILL.
//!
//! Heartbeats say the bench process runs, not that its main thread does:
//! the dashboard is busy for minutes in a model upload and must keep its
//! sessions. A bench stuck on its main thread keeps its sessions until it
//! is killed, which ends them at once.
//!
//! The engine is expected beside the probe, at `DIR/zzz` — the layout the
//! bootstrap uploads, as on Android.
//!
//! `run` is the same session for one command at a time: discovery's
//! identity query, the bootstrap's checks, and uploads streamed as stdin.

const std = @import("std");
const builtin = @import("builtin");
const net = @import("net_compat");
const proto = @import("proto");
const time_compat = @import("time_compat");
const ssh_askpass = @import("ssh_askpass.zig");
const ssh_client = @import("ssh_client.zig");
const ssh_login = @import("ssh_login.zig");
const process = @import("process.zig");

/// Two parts of the endpoint `parse` was given, which it borrows.
pub const Endpoint = struct {
    host: []const u8,
    dir: []const u8,
};

pub const prefix = "ssh:";

/// The application's Io. Spawning needs one that owns an allocator (process
/// spawn builds its argv and environment in an arena) and carries the real
/// environment, so ssh still finds SSH_AUTH_SOCK and agent-held keys. A bare
/// single-threaded Io has neither.
///
/// This and the two below are set at startup, before any session or check;
/// every thread only reads them from then on.
var app_io: ?std.Io = null;
/// The ssh every host is reached with.
var app_client: ssh_client.Client = .{};
/// The environment of every ssh the bench starts, but a login: the bench's
/// own plus the askpass route (`ssh_askpass.guarded`), so no ssh in the
/// tree — a ProxyJump's hop included — can ask anything on the terminal.
/// Null inherits the bench's environment as it is.
var app_environ: ?*const std.process.Environ.Map = null;

pub fn setClient(client: ssh_client.Client) void {
    app_client = client;
}

pub fn clientInfo() ssh_client.Client {
    return app_client;
}

pub fn setIo(io: std.Io) void {
    app_io = io;
}

pub fn appIo() ?std.Io {
    return app_io;
}

/// `map` is borrowed from then on.
pub fn setEnviron(map: ?*const std.process.Environ.Map) void {
    app_environ = map;
}

/// The environment `setEnviron` gave every ssh but a login.
pub fn guardedEnviron() ?*const std.process.Environ.Map {
    return app_environ;
}

/// Hello over SSH pays a handshake (≈0.3 s on a LAN) and, on first contact,
/// key exchange; the 1 s socket budget is too tight for that.
pub const hello_timeout_ns: i128 = 8 * std.time.ns_per_s;

pub fn isSsh(endpoint: []const u8) bool {
    return std.mem.startsWith(u8, endpoint, prefix);
}

/// `ssh:HOST:DIR`. HOST is anything `ssh` resolves (an alias from
/// ~/.ssh/config, `user@host`, an IPv4 address); it may not contain ':' or
/// whitespace, or start with '-' (it would be parsed as an option). DIR is
/// absolute: the remote home is never guessed from this machine's
/// environment. Both borrow `endpoint`.
pub fn parse(endpoint: []const u8) !Endpoint {
    if (!isSsh(endpoint)) return error.NotSshEndpoint;
    const rest = endpoint[prefix.len..];
    const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return error.SshEndpointMissingDir;
    const host = rest[0..colon];
    const dir = rest[colon + 1 ..];
    if (host.len == 0) return error.SshEndpointMissingHost;
    if (!validHost(host)) return error.SshEndpointBadHost;
    if (dir.len == 0 or dir[0] != '/') return error.SshEndpointDirNotAbsolute;
    return .{ .host = host, .dir = dir };
}

/// The host of `ssh:HOST` — a host with nothing named on it yet, which
/// setup turns into `ssh:HOST:DIR` by staging the probe and engine. Null
/// for every other endpoint. It borrows `endpoint`.
pub fn bareHost(endpoint: []const u8) ?[]const u8 {
    if (!isSsh(endpoint)) return null;
    const host = endpoint[prefix.len..];
    if (std.mem.indexOfScalar(u8, host, ':') != null or !validHost(host)) return null;
    return host;
}

/// POSIX single-quoting: the remote login shell sees `arg` as exactly one
/// word whatever it contains. `ssh` joins its command arguments with spaces
/// and hands the result to that shell, so every interpolated path is quoted
/// once, here.
pub fn writeQuoted(writer: *std.Io.Writer, arg: []const u8) !void {
    try writer.writeByte('\'');
    for (arg) |c| {
        if (c == '\'') {
            try writer.writeAll("'\\''");
        } else {
            try writer.writeByte(c);
        }
    }
    try writer.writeByte('\'');
}

/// What starts the probe of `dir` on the host. Written to `buf`, and borrows it.
fn remoteCommand(buf: []u8, dir: []const u8) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    try writeQuoted(&writer, dir);
    try writer.writeAll("/zzzprobe --stdio --allow-exec --engine ");
    try writeQuoted(&writer, dir);
    try writer.writeAll("/zzz");
    return writer.buffered();
}

pub const Argv = ssh_client.Argv;

/// The argv the bench runs. `BatchMode` means ssh never prompts — a missing
/// key or an unknown host key fails fast instead of hanging the dashboard
/// behind an invisible prompt.
///
/// The result is a part of `buf`. Its arguments borrow `host`, `command`, and
/// strings that last as long as the bench: the client's path, and that of the
/// login the host is reached through.
pub fn argv(buf: *Argv, host: []const u8, command: []const u8) ![]const []const u8 {
    // A host logged in to (`ssh_login`) is reached through its master.
    if (ssh_login.controlPath(host)) |control_path| return app_client.viaMasterArgv(buf, host, command, control_path);
    return app_client.argv(buf, host, command);
}

/// Start the session and return our end of the socketpair, non-blocking
/// like every other probe connection. ssh's stderr is discarded here; a
/// failure surfaces as end-of-input before Hello.
pub fn connect(endpoint: []const u8) !net.fd_t {
    const ep = try parse(endpoint);
    var command_buf: [2048]u8 = undefined;
    const command = try remoteCommand(&command_buf, ep.dir);
    var argv_buf: Argv = undefined;
    return startSession(try argv(&argv_buf, ep.host, command), .{});
}

/// How a session paces itself. Tests shorten it.
pub const Timing = struct {
    /// How often an armed session tells its probe the bench is still there.
    heartbeat_interval_ns: i128 = 3 * std.time.ns_per_s,
    /// How long ssh gets to leave once its input has ended, and again once
    /// it has been sent SIGTERM.
    exit_grace_ns: i128 = 2 * std.time.ns_per_s,
    /// How long frames may wait with ssh taking none of its input before
    /// the session is given up as wedged. A live ssh keeps reading: the
    /// probe reads its own input on every pass, and the bench's frames are
    /// a few bytes a second.
    input_stall_ns: i128 = 20 * std.time.ns_per_s,
};

/// The limit an armed session asks its probe to keep: five heartbeats. A
/// Wi-Fi hiccup costs nothing; a bench gone for good costs its host fifteen
/// seconds of a run nobody is reading.
pub const heartbeat_idle_ms: u32 = 15_000;

/// How long the bench hears nothing at all on an SSH session before it
/// treats the session as lost and reconnects: past the probe's own idle
/// limit, so a network stall the probe would sit out costs no run here
/// either. ssh's own keep-alives would take 45 s to give up.
pub const silence_ns: i128 = 20 * std.time.ns_per_s;

/// How long the bench's own exit waits for its sessions' ssh to leave:
/// past both of a supervisor's exit graces.
pub const shutdown_wait_ns: i128 = 5 * std.time.ns_per_s;

fn startSession(child_argv: []const []const u8, timing: Timing) !net.fd_t {
    const io = app_io orelse return error.SshTransportUnconfigured;
    const fds = try sessionPair();
    const ours = fds[0];
    errdefer net.close(ours);
    var relay_owned = false;
    errdefer if (!relay_owned) net.close(fds[1]);

    // ssh writes the probe's frames straight into the pair, as its stdout.
    // Its stdin is a pipe only the supervisor writes: the bench's frames,
    // and heartbeats between them. A blocking socket for ssh, which, like
    // most programs, assumes blocking stdio.
    const relay_end: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    var child = try process.spawn(io, .{
        .argv = child_argv,
        .environ_map = app_environ,
        .stdin = .pipe,
        .stdout = .{ .file = relay_end },
        .stderr = .ignore,
    });
    errdefer process.cleanup(&child, io);
    try net.setNonBlocking(child.stdin.?.handle);
    try net.setNonBlocking(ours);

    const supervisor = try std.heap.page_allocator.create(Supervisor);
    errdefer std.heap.page_allocator.destroy(supervisor);
    supervisor.* = .{ .bench_fd = ours, .relay_fd = fds[1], .child = child, .original_pid = child.id.?, .io = io, .timing = timing };
    try register(supervisor);
    errdefer unregister(supervisor);
    const thread = try std.Thread.spawn(.{}, Supervisor.run, .{supervisor});
    thread.detach();
    relay_owned = true;
    return ours;
}

/// A session's own thread. It is ssh's only waiter and the only writer of
/// its input: the bench's frames, passed on whole, and, once the probe has
/// offered them, heartbeats between them. When the bench closes its end,
/// ssh's input ends; an ssh that does not leave then is sent SIGTERM and,
/// failing that, SIGKILL. When ssh leaves first, the pair is closed behind
/// it, which the bench reads as the end of the session.
const Supervisor = struct {
    /// The bench's end, by number, for `armHeartbeat`; -1 once the bench has
    /// closed it, after which the number may belong to another session.
    bench_fd: net.fd_t,
    /// Our end of the pair: the bench's frames come out of it, and ssh writes
    /// the probe's into it as its stdout.
    relay_fd: net.fd_t,
    child: std.process.Child,
    original_pid: std.posix.pid_t,
    io: std.Io,
    timing: Timing,
    /// Which of two sessions given the same number came later.
    serial: u64 = 0,
    /// The idle limit to announce, in ms. Zero leaves the session unarmed.
    heartbeat_ms: std.atomic.Value(u32) = .init(0),
    diagnostic_signal: std.atomic.Value(u32) = .init(0),
    last_heartbeat_ns: std.atomic.Value(i64) = .init(0),
    /// The bench is exiting (`shutdownAll`).
    stop: std.atomic.Value(bool) = .init(false),
    next_heartbeat_ns: i128 = 0,
    /// Bytes from the bench that are not yet a whole frame.
    pending: [proto.max_frame_bytes]u8 = undefined,
    pending_len: usize = 0,
    /// Whole frames on their way to ssh. Only whole frames enter it, so a
    /// heartbeat queued at any moment lands between two of them.
    out: [2 * proto.max_frame_bytes]u8 = undefined,
    out_start: usize = 0,
    out_end: usize = 0,
    /// When ssh last took input, or `out` last filled from empty.
    last_input_ns: i128 = 0,
    /// The bench's stream stopped parsing as frames: it goes on as it came,
    /// with nothing put between its bytes, and the probe deals with it.
    raw: bool = false,

    const poll_ms: i64 = 100;

    fn run(self: *Supervisor) void {
        self.relay();
        self.endSsh();
        net.close(self.relay_fd);
        unregister(self);
        std.heap.page_allocator.destroy(self);
    }

    /// Until the bench closes its end, ssh leaves, or the bench exits.
    fn relay(self: *Supervisor) void {
        while (!self.stop.load(.acquire)) {
            if (self.sshGone()) return;
            self.heartbeat();
            var pfds: [2]std.posix.pollfd = undefined;
            var count: usize = 0;
            var relay_slot: ?usize = null;
            if (self.pending_len < self.pending.len) {
                relay_slot = count;
                pfds[count] = .{ .fd = self.relay_fd, .events = std.posix.POLL.IN, .revents = 0 };
                count += 1;
            }
            if (self.out_end > self.out_start) {
                pfds[count] = .{ .fd = self.child.stdin.?.handle, .events = std.posix.POLL.OUT, .revents = 0 };
                count += 1;
            }
            _ = std.posix.poll(pfds[0..count], self.waitMs()) catch return;
            if (relay_slot) |slot| {
                if (pfds[slot].revents != 0 and !self.take()) return;
            } else if (self.benchClosed()) {
                return;
            }
            if (self.out_end > self.out_start and !self.flush()) return;
            // ssh is wedged: frames have waited too long with none of them
            // taken. With both buffers full this is also the only way out,
            // since the relay end is not read then, and a bench that has
            // closed its end could not be seen to.
            if (self.out_end > self.out_start and
                time_compat.nanoTimestamp() - self.last_input_ns > self.timing.input_stall_ns) return;
        }
    }

    /// Until the next heartbeat is due, within `poll_ms`: often enough to
    /// see ssh leave and the bench exit.
    fn waitMs(self: *const Supervisor) i32 {
        if (self.heartbeat_ms.load(.acquire) == 0 or self.raw) return @intCast(poll_ms);
        const until_ns = self.next_heartbeat_ns - time_compat.nanoTimestamp();
        return @intCast(std.math.clamp(@divTrunc(until_ns, std.time.ns_per_ms), 0, poll_ms));
    }

    /// With no room to read, whether the bench has closed its end anyway:
    /// its frames have nowhere to go now. Darwin reports a closed peer only
    /// alongside POLLIN, which unread data keeps raised, so this is a
    /// separate look that does not wait, once per pass.
    fn benchClosed(self: *Supervisor) bool {
        var pfd = [_]std.posix.pollfd{.{ .fd = self.relay_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        _ = std.posix.poll(&pfd, 0) catch return true;
        if (pfd[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) == 0) return false;
        closedByBench(self);
        return true;
    }

    /// Read what the bench sent and queue every whole frame. False when the
    /// bench has closed its end.
    fn take(self: *Supervisor) bool {
        const n = recvNow(self.relay_fd, self.pending[self.pending_len..]) catch |err| switch (err) {
            error.WouldBlock => return true,
            // Linux resets the pair when the bench closes with the
            // probe's frames unread, which with telemetry streaming is
            // nearly always: a close all the same.
            error.ReadFailed => {
                closedByBench(self);
                return false;
            },
        };
        if (n == 0) {
            closedByBench(self);
            return false;
        }
        self.pending_len += n;
        self.queueFrames();
        return true;
    }

    /// Whole frames from `pending` into `out`, as far as both allow.
    fn queueFrames(self: *Supervisor) void {
        while (self.pending_len > 0) {
            const span: usize = if (self.raw) self.pending_len else switch (proto.frameSpan(self.pending[0..self.pending_len])) {
                .need_more => return,
                .total => |total| total,
                .desync => blk: {
                    self.raw = true;
                    break :blk self.pending_len;
                },
            };
            if (span > self.pending_len) return;
            if (!self.queue(self.pending[0..span])) return;
            std.mem.copyForwards(u8, self.pending[0 .. self.pending_len - span], self.pending[span..self.pending_len]);
            self.pending_len -= span;
        }
    }

    fn queue(self: *Supervisor, bytes: []const u8) bool {
        if (self.out.len - self.out_end < bytes.len and self.out_start > 0) {
            const queued = self.out_end - self.out_start;
            std.mem.copyForwards(u8, self.out[0..queued], self.out[self.out_start..self.out_end]);
            self.out_start = 0;
            self.out_end = queued;
        }
        if (self.out.len - self.out_end < bytes.len) return false;
        if (self.out_end == self.out_start) self.last_input_ns = time_compat.nanoTimestamp();
        @memcpy(self.out[self.out_end..][0..bytes.len], bytes);
        self.out_end += bytes.len;
        return true;
    }

    /// Hand ssh what it will take now. False once it takes nothing more:
    /// it has left.
    fn flush(self: *Supervisor) bool {
        while (self.out_end > self.out_start) {
            const n = net.write(self.child.stdin.?.handle, self.out[self.out_start..self.out_end]) catch |err| switch (err) {
                error.WouldBlock => return true,
                else => return false,
            };
            self.out_start += n;
            self.last_input_ns = time_compat.nanoTimestamp();
        }
        self.out_start = 0;
        self.out_end = 0;
        // Frames held back for room can go now.
        self.queueFrames();
        return true;
    }

    /// Queue a heartbeat when one is due, behind the frames already queued.
    fn heartbeat(self: *Supervisor) void {
        const idle_ms = self.heartbeat_ms.load(.acquire);
        if (idle_ms == 0 or self.raw) return;
        const now_ns = time_compat.nanoTimestamp();
        if (now_ns < self.next_heartbeat_ns) return;
        const frame: proto.Heartbeat = .{ .idle_timeout_ms = idle_ms };
        // A beat with no room to queue is skipped, not retried at once:
        // ssh is taking nothing, and retrying every pass would spin.
        if (self.queue(std.mem.asBytes(&frame))) self.last_heartbeat_ns.store(@intCast(now_ns), .release);
        self.next_heartbeat_ns = now_ns + self.timing.heartbeat_interval_ns;
    }

    /// Whether ssh has left, reaping it if so. The supervisor is its only
    /// waiter, so this reap races nothing.
    fn sshGone(self: *Supervisor) bool {
        const signal = self.diagnostic_signal.swap(0, .acq_rel);
        if (signal != 0) if (self.child.id) |owned_pid| {
            std.posix.kill(owned_pid, @enumFromInt(signal)) catch {};
        };
        // A pid this process cannot wait for is as good as exited.
        const term = process.poll(&self.child) catch {
            self.child.id = null;
            return true;
        };
        return term != null;
    }

    /// The session is over at the bench, or the bench is exiting. ssh's
    /// input ends, which the probe reads as the end of its session, and ssh
    /// leaves after it. One that does not, within its grace, is sent
    /// SIGTERM, then SIGKILL.
    fn endSsh(self: *Supervisor) void {
        if (self.child.stdin) |stdin| {
            stdin.close(self.io);
            self.child.stdin = null;
        }
        const pid = self.child.id orelse return;
        if (self.leavesWithin(self.timing.exit_grace_ns)) return;
        std.posix.kill(pid, .TERM) catch {};
        if (self.leavesWithin(self.timing.exit_grace_ns)) return;
        std.posix.kill(pid, .KILL) catch {};
        while (!self.sshGone()) std.Io.sleep(self.io, .fromMilliseconds(5), .awake) catch {};
    }

    fn leavesWithin(self: *Supervisor, grace_ns: i128) bool {
        const deadline_ns = time_compat.nanoTimestamp() + grace_ns;
        while (!self.sshGone()) {
            if (time_compat.nanoTimestamp() >= deadline_ns) return false;
            std.Io.sleep(self.io, .fromMilliseconds(10), .awake) catch {};
        }
        return true;
    }
};

/// What is waiting on the relay end, without blocking. ssh shares that
/// descriptor as its stdout and sets its flags as it likes, so the read
/// asks per call instead.
fn recvNow(fd: net.fd_t, buf: []u8) error{ WouldBlock, ReadFailed }!usize {
    while (true) {
        if (builtin.os.tag == .linux) {
            const rc = std.os.linux.recvfrom(fd, buf.ptr, buf.len, std.os.linux.MSG.DONTWAIT, null, null);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => return rc,
                .INTR => continue,
                .AGAIN => return error.WouldBlock,
                else => return error.ReadFailed,
            }
        } else {
            const rc = std.c.recv(fd, buf.ptr, buf.len, std.c.MSG.DONTWAIT);
            if (rc >= 0) return @intCast(rc);
            switch (std.posix.errno(rc)) {
                .INTR => continue,
                .AGAIN => return error.WouldBlock,
                else => return error.ReadFailed,
            }
        }
    }
}

// The live sessions, so the bench can arm one after its Hello and end them
// all when it exits. `registry_mutex` guards all but their count.
const max_sessions = 32;
var registry_mutex: std.Io.Mutex = .init;
var registry: [max_sessions]?*Supervisor = @splat(null);
var registry_serial: u64 = 0;
var live_sessions: std.atomic.Value(u32) = .init(0);

fn register(supervisor: *Supervisor) error{TooManySshSessions}!void {
    registry_mutex.lockUncancelable(supervisor.io);
    defer registry_mutex.unlock(supervisor.io);
    for (&registry) |*slot| {
        if (slot.* != null) continue;
        registry_serial += 1;
        supervisor.serial = registry_serial;
        slot.* = supervisor;
        _ = live_sessions.fetchAdd(1, .acq_rel);
        return;
    }
    return error.TooManySshSessions;
}

fn unregister(supervisor: *Supervisor) void {
    registry_mutex.lockUncancelable(supervisor.io);
    defer registry_mutex.unlock(supervisor.io);
    for (&registry) |*slot| {
        if (slot.* != supervisor) continue;
        slot.* = null;
        _ = live_sessions.fetchSub(1, .acq_rel);
        return;
    }
}

fn closedByBench(supervisor: *Supervisor) void {
    registry_mutex.lockUncancelable(supervisor.io);
    defer registry_mutex.unlock(supervisor.io);
    supervisor.bench_fd = -1;
}

/// The probe at the far end of the session the bench holds as `fd` ends
/// sessions gone quiet. From now on, tell it every `heartbeat_interval_ns`
/// that this one has not, with `idle_ms` as its limit. The bench calls this
/// once the probe's Hello offers heartbeats; an unarmed session sends
/// nothing of its own.
pub fn armHeartbeat(fd: net.fd_t, idle_ms: u32) void {
    const io = app_io orelse return;
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);
    if (newestFor(fd)) |supervisor| supervisor.heartbeat_ms.store(idle_ms, .release);
}

/// The latest session the bench holds as `fd`: a number the bench closed may
/// come back for the next session before the first one's supervisor has
/// noticed. Called with `registry_mutex` held.
fn newestFor(fd: net.fd_t) ?*Supervisor {
    var newest: ?*Supervisor = null;
    for (registry) |entry| {
        const supervisor = entry orelse continue;
        if (supervisor.bench_fd != fd) continue;
        if (newest == null or supervisor.serial > newest.?.serial) newest = supervisor;
    }
    return newest;
}

/// End every session still open, for the bench's own exit: each probe sees
/// its input end, and each ssh is given until `timeout_ns` to leave — within
/// its supervisor's own escalation — so none stays behind on this machine.
pub fn shutdownAll(timeout_ns: i128) void {
    const io = app_io orelse return;
    {
        registry_mutex.lockUncancelable(io);
        defer registry_mutex.unlock(io);
        for (registry) |entry| {
            if (entry) |supervisor| supervisor.stop.store(true, .release);
        }
    }
    const deadline_ns = time_compat.nanoTimestamp() + timeout_ns;
    while (live_sessions.load(.acquire) > 0 and time_compat.nanoTimestamp() < deadline_ns) {
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    // Then the logins' masters, which carried those sessions.
    ssh_login.shutdownAll();
}

/// Private checker control: a serial guards against descriptor reuse. Signals
/// are executed by the supervisor, which remains the only waiter/child owner.
pub const DiagnosticHandle = struct { fd: net.fd_t, serial: u64, pid: std.posix.pid_t };

pub fn diagnosticHandle(fd: net.fd_t) !DiagnosticHandle {
    const io = app_io orelse return error.SshTransportUnconfigured;
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);
    const supervisor = newestFor(fd) orelse return error.SessionEnded;
    return .{ .fd = fd, .serial = supervisor.serial, .pid = supervisor.original_pid };
}

/// Have the session's supervisor send `sig` to its ssh, while the bench still
/// holds the session. Pausing heartbeats is `armHeartbeat(fd, 0)`.
pub fn signalSsh(handle: DiagnosticHandle, sig: std.posix.SIG) !void {
    const io = app_io orelse return error.SshTransportUnconfigured;
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);
    const supervisor = sessionFor(handle) orelse return error.SessionEnded;
    if (supervisor.bench_fd != handle.fd) return error.SessionEnded;
    supervisor.diagnostic_signal.store(@intFromEnum(sig), .release);
}

/// When the session last queued a heartbeat, or 0 before its first.
pub fn diagnosticHeartbeat(handle: DiagnosticHandle) ?i64 {
    const io = app_io orelse return null;
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);
    const supervisor = sessionFor(handle) orelse return null;
    return supervisor.last_heartbeat_ns.load(.acquire);
}

/// The registered session a handle names. Called with `registry_mutex` held.
fn sessionFor(handle: DiagnosticHandle) ?*Supervisor {
    for (registry) |entry| {
        const supervisor = entry orelse continue;
        if (supervisor.serial == handle.serial) return supervisor;
    }
    return null;
}

pub fn sessionsEnded() bool {
    return live_sessions.load(.acquire) == 0;
}

/// The session's socketpair, both ends close-on-exec. ssh receives the
/// child end as its stdin and stdout, where dup2 clears the flag; an
/// inherited copy of the bench's end would let ssh hold the connection
/// open itself, so the bench closing it would not be end-of-input, and a
/// dashboard that dropped a session would leave ssh and the remote probe
/// running until the bench exited. Linux sets the flag atomically; Darwin
/// has no SOCK_CLOEXEC, so it is set before anything is spawned.
fn sessionPair() ![2]std.posix.fd_t {
    const cloexec_type: u32 = if (builtin.os.tag == .linux) std.posix.SOCK.CLOEXEC else 0;
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(
        @intCast(std.posix.AF.UNIX),
        @intCast(std.posix.SOCK.STREAM | cloexec_type),
        0,
        &fds,
    ) != 0) return error.SocketPairFailed;
    errdefer for (fds) |fd| net.close(fd);
    for (fds) |fd| {
        if (std.c.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) == -1) return error.SocketPairFailed;
    }
    return fds;
}

/// Hosts the bench will put after `--`: UTF-8 without a colon, whitespace or a
/// control character, and with a name on both sides of an `@`. Nothing else is
/// a host to ssh, or fits in a report's JSON.
pub fn validHost(host: []const u8) bool {
    if (host.len == 0 or host[0] == '-' or host[0] == '@' or host[host.len - 1] == '@') return false;
    const text = std.unicode.Utf8View.init(host) catch return false;
    var characters = text.iterator();
    while (characters.nextCodepoint()) |c| {
        if (c == ':' or c <= ' ' or (c >= 0x7f and c <= 0x9f)) return false;
    }
    return true;
}

/// What `validHost` asks of a host, for a message about one it refused.
pub const host_rule = "a host may not be empty, start with '-', start or end with '@', or hold ':', whitespace, control characters or invalid UTF-8";

pub const RunOptions = struct {
    /// Budget for the remote command's output once its input is sent,
    /// connection included; on expiry `run` ends ssh and returns
    /// `error.Timeout`.
    timeout_s: u32,
    /// Streamed to the remote command as its stdin — how uploads travel,
    /// so they take the same session options, host checks and quoting as
    /// everything else, with no scp or sftp to configure.
    input: ?Input = null,
    /// With no `input`: stdin held open until this many bytes of stdout are
    /// in, then ended. For the probe's `--stdio`, which takes an end of input
    /// before its Hello for the bench leaving (`error.HungUp`).
    answer_bytes: ?usize = null,
    stdout_limit: usize = 256 * 1024,
    limits: Limits = .{},
};

/// Limits on a whole command, its upload included. A model upload sets none, and
/// has only `Input.stall_ms`; the SSH check sets a deadline.
pub const Limits = process.Limits;

pub const Input = struct {
    file: std.Io.File,
    /// How long the remote side may take none of it. `run` then ends ssh and
    /// returns `error.UploadStalled`.
    stall_ms: u32 = process.transfer_idle_ms,
    progress: ?Progress = null,
};

/// Bytes handed to ssh so far — the only upload progress this side can
/// see, and close to the truth: ssh keeps little of it buffered.
pub const Progress = struct {
    context: *anyopaque,
    sent: *const fn (context: *anyopaque, bytes: u64) void,
};

/// What a remote command wrote and how ssh ended. `deinit` frees the output,
/// with the allocator given to `run`.
pub const Run = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: Run, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }

    pub fn succeeded(self: Run) bool {
        return self.term == .exited and self.term.exited == 0;
    }

    /// Why ssh itself failed. Its own failures exit 255; any other status
    /// is the remote command's.
    pub fn sshFailure(self: Run) ?Failure {
        if (self.term != .exited or self.term.exited != 255) return null;
        return classify(self.stderr);
    }
};

/// One remote command over a fresh session, output collected. `command`
/// reaches the remote login shell as one string; quote what it interpolates
/// with `writeQuoted`.
///
/// `host`, `command` and the input's file are borrowed until it returns. The
/// caller frees the result with `gpa`.
pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    host: []const u8,
    command: []const u8,
    options: RunOptions,
) !Run {
    if (!validHost(host)) return error.SshEndpointBadHost;
    try options.limits.check();
    std.debug.assert(options.input == null or options.answer_bytes == null);
    var argv_buf: Argv = undefined;
    var child = try process.spawn(io, .{
        .argv = try argv(&argv_buf, host, command),
        .stdin = if (options.input != null or options.answer_bytes != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .environ_map = app_environ,
    });
    defer process.cleanup(&child, io);
    if (options.input) |input| try feed(io, &child, input, options.limits);

    // A deadline, not a duration: one that restarted on every read would
    // never end for a trickling remote.
    var limits = options.limits;
    limits.deadline_ns = @min(limits.deadline_ns, time_compat.nanoTimestamp() + @as(i128, options.timeout_s) * std.time.ns_per_s);
    const output = if (options.answer_bytes) |bytes|
        try process.collectAnswered(gpa, io, &child, options.stdout_limit, limits, bytes)
    else
        try process.collect(gpa, io, &child, options.stdout_limit, limits);
    return .{ .term = output.term, .stdout = output.stdout, .stderr = output.stderr };
}

/// All of `input` into the child's stdin, then end-of-input: that is how
/// the remote `cat` knows the file is complete. A failed write means ssh
/// is gone (refused, the far side out of space); the feed stops, and the
/// exit status and stderr collected next say why. A failed local read is
/// returned instead — sending a truncated file would read as a checksum
/// mismatch, which it is not.
///
/// Each wait for ssh to take more is bounded by `input.stall_ms`. ssh reads its
/// stdin only as fast as the remote command consumes it, so a command that
/// stops — `cat` on a hung filesystem — fills the pipe while the server
/// still answers every keep-alive. Unbounded, that write would hang.
///
/// Output is drained only after the feed. That is safe because every
/// command fed this way writes nothing before its input ends, and ssh's
/// own diagnostics are a few lines, far below a pipe's 64 KiB.
fn feed(io: std.Io, child: *std.process.Child, input: Input, limits: Limits) !void {
    const stdin = child.stdin.?;
    defer {
        stdin.close(io);
        child.stdin = null;
    }
    try net.setNonBlocking(stdin.handle);
    var buf: [64 * 1024]u8 = undefined;
    var sent: u64 = 0;
    while (true) {
        try limits.check();
        const n = input.file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        if (n == 0) return;
        writeWithin(stdin.handle, buf[0..n], input.stall_ms, limits) catch |err| switch (err) {
            error.UploadStalled, error.Timeout, error.Interrupted => return err,
            // ssh is gone; its exit status and stderr say why.
            else => return,
        };
        sent += n;
        if (input.progress) |progress| progress.sent(progress.context, sent);
    }
}

/// All of `bytes` into a non-blocking pipe, waiting at most `stall_ms`
/// whenever it is full, and never past `limits`.
fn writeWithin(fd: std.posix.fd_t, bytes: []const u8, stall_ms: u32, limits: Limits) !void {
    var written: usize = 0;
    var last_progress = time_compat.nanoTimestamp();
    while (written < bytes.len) {
        try limits.check();
        written += net.write(fd, bytes[written..]) catch |err| switch (err) {
            error.WouldBlock => {
                var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
                if (time_compat.nanoTimestamp() - last_progress >= @as(i128, stall_ms) * std.time.ns_per_ms) return error.UploadStalled;
                _ = try std.posix.poll(&pfd, @min(stall_ms, 100));
                continue;
            },
            else => |e| return e,
        };
        last_progress = time_compat.nanoTimestamp();
    }
}

/// What stopped ssh from running the command, read off its own message so
/// the report can name the fix. `BatchMode` and the askpass route turn every
/// prompt into one of these instead of a hang.
pub const Failure = enum {
    /// Every key this machine offered was refused, and the host takes
    /// nothing else.
    auth,
    /// The host, or a jump host on the way, asks for a password, a one-time
    /// code or a key's passphrase: someone has to type it (`ssh_login`).
    password,
    /// A host key never seen before, which someone has to check.
    new_host_key,
    /// The host key differs from the one this machine knows: refused.
    host_key_changed,
    unresolved,
    /// Timed out, refused, no route: nothing answered on port 22.
    no_answer,
    other,

    /// A device row's transport state. Static.
    pub fn state(self: Failure) []const u8 {
        return switch (self) {
            .auth => "auth-failed",
            .password => "password",
            .new_host_key => "new-host-key",
            .host_key_changed => "host-key-changed",
            .unresolved => "unresolved",
            .no_answer => "unreachable",
            .other => "ssh-error",
        };
    }

    /// What a person can do about it. Static.
    pub fn hint(self: Failure) []const u8 {
        return switch (self) {
            .auth => "authorize this machine's key on it (ssh-copy-id), or add the key to the agent (ssh-add)",
            .password => "select it in a terminal and type the password at ssh's own prompt, " ++
                "or authorize this machine's key on it (ssh-copy-id)",
            .new_host_key => "select it in a terminal to check its fingerprint, or connect once with plain `ssh`",
            .host_key_changed => "its host key changed; find out why before connecting (ssh-keygen -R forgets the old key)",
            .unresolved => "check the name; an address or a ~/.ssh/config alias works too",
            .no_answer => "check it is powered on and reachable from this network",
            .other => "run `ssh <host> true` to see ssh's own message",
        };
    }

    /// Whether someone typing at ssh's own prompt can get past it.
    pub fn needsLogin(self: Failure) bool {
        return self == .password or self == .new_host_key;
    }

    /// A row state that a login can get past.
    pub fn isLoginState(row_state: []const u8) bool {
        return std.mem.eql(u8, row_state, Failure.password.state()) or
            std.mem.eql(u8, row_state, Failure.new_host_key.state());
    }
};

pub fn classify(stderr: []const u8) Failure {
    // A changed key prints a page of warnings that also mention
    // authentication and verification, so it goes first.
    if (contains(stderr, "REMOTE HOST IDENTIFICATION HAS CHANGED")) return .host_key_changed;
    // A hop asked our askpass helper, which ended it: say what it wanted.
    if (ssh_askpass.reported(stderr)) |asked| return switch (asked) {
        .secret => .password,
        .host_key => .new_host_key,
    };
    if (contains(stderr, "Host key verification failed") or contains(stderr, "host key is known for")) return .new_host_key;
    // `Permission denied (publickey,password).` names what the host takes;
    // BatchMode tried only the keys.
    if (deniedMethods(stderr)) |methods| return if (takesTypedLogin(methods)) .password else .auth;
    if (contains(stderr, "Permission denied")) return .auth;
    if (contains(stderr, "Could not resolve hostname")) return .unresolved;
    for ([_][]const u8{
        "timed out",
        "No route to host",
        "Connection refused",
        "Network is unreachable",
        "Host is down",
    }) |symptom| {
        if (contains(stderr, symptom)) return .no_answer;
    }
    return .other;
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

/// The methods in ssh's `Permission denied (publickey,password).`
fn deniedMethods(stderr: []const u8) ?[]const u8 {
    const lead = "Permission denied (";
    const at = std.mem.indexOf(u8, stderr, lead) orelse return null;
    const rest = stderr[at + lead.len ..];
    const end = std.mem.indexOfAny(u8, rest, ")\r\n") orelse return null;
    if (rest[end] != ')') return null;
    return rest[0..end];
}

/// Whether the host takes something a person types: a password, or
/// keyboard-interactive (one-time codes, PAM prompts).
fn takesTypedLogin(methods: []const u8) bool {
    var names = std.mem.splitScalar(u8, methods, ',');
    while (names.next()) |name| {
        if (std.mem.eql(u8, name, "password") or std.mem.eql(u8, name, "keyboard-interactive")) return true;
    }
    return false;
}

test "ssh endpoints parse host and an absolute remote directory" {
    const ep = try parse("ssh:test-board:/home/bench/.cache/zzzbench/zzz-1a2b3c");
    try std.testing.expectEqualStrings("test-board", ep.host);
    try std.testing.expectEqualStrings("/home/bench/.cache/zzzbench/zzz-1a2b3c", ep.dir);
    const user = try parse("ssh:bench@192.0.2.10:/srv/zzz");
    try std.testing.expectEqualStrings("bench@192.0.2.10", user.host);
}

test "ssh endpoints refuse what ssh or the remote shell would misread" {
    try std.testing.expectError(error.NotSshEndpoint, parse("tcp:7779"));
    try std.testing.expectError(error.SshEndpointMissingDir, parse("ssh:pi"));
    try std.testing.expectError(error.SshEndpointMissingHost, parse("ssh::/srv"));
    try std.testing.expectError(error.SshEndpointBadHost, parse("ssh:-oProxyCommand=x:/srv"));
    try std.testing.expectError(error.SshEndpointDirNotAbsolute, parse("ssh:pi:~/zzz"));
    try std.testing.expectError(error.SshEndpointDirNotAbsolute, parse("ssh:pi:"));
}

test "the remote command quotes every path once" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "'/srv/zzz'/zzzprobe --stdio --allow-exec --engine '/srv/zzz'/zzz",
        try remoteCommand(&buf, "/srv/zzz"),
    );
    try std.testing.expectEqualStrings(
        "'/srv/it'\\''s here'/zzzprobe --stdio --allow-exec --engine '/srv/it'\\''s here'/zzz",
        try remoteCommand(&buf, "/srv/it's here"),
    );
}

test "ssh's own failures are told apart so the report can name the fix" {
    try std.testing.expectEqual(Failure.password, classify("bench@board.example: Permission denied (publickey,password).\r\n"));
    try std.testing.expectEqual(Failure.password, classify("pi: Permission denied (publickey,keyboard-interactive).\r\n"));
    try std.testing.expectEqual(Failure.auth, classify("git@github.com: Permission denied (publickey).\r\n"));
    try std.testing.expectEqual(Failure.auth, classify("Permission denied, please try again.\r\n"));
    try std.testing.expectEqual(Failure.new_host_key, classify("No ED25519 host key is known for pi and you have requested strict checking.\r\nHost key verification failed.\r\n"));
    try std.testing.expectEqual(Failure.new_host_key, classify("Host key verification failed.\r\n"));
    try std.testing.expectEqual(Failure.host_key_changed, classify(
        "@@@@@\r\n@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\r\n" ++
            "Host key verification failed.\r\nPermission denied (publickey).\r\n",
    ));
    // A hop behind a ProxyJump asked the askpass helper, which ended it.
    try std.testing.expectEqual(Failure.password, classify(
        ssh_askpass.marker ++ "secret\nConnection closed by UNKNOWN port 65535\r\n",
    ));
    try std.testing.expectEqual(Failure.new_host_key, classify(ssh_askpass.marker ++ "host_key\n"));
    try std.testing.expect(Failure.password.needsLogin() and Failure.new_host_key.needsLogin());
    try std.testing.expect(!Failure.auth.needsLogin() and !Failure.host_key_changed.needsLogin());
    try std.testing.expect(Failure.isLoginState("password") and Failure.isLoginState("new-host-key"));
    try std.testing.expect(!Failure.isLoginState("auth-failed") and !Failure.isLoginState("ready"));
    try std.testing.expectEqual(Failure.unresolved, classify("ssh: Could not resolve hostname nope.invalid: nodename nor servname provided, or not known\r\n"));
    try std.testing.expectEqual(Failure.no_answer, classify("ssh: connect to host 192.0.2.7 port 22: Operation timed out\r\n"));
    try std.testing.expectEqual(Failure.no_answer, classify("ssh: connect to host 192.0.2.10 port 22: Connection refused\r\n"));
    try std.testing.expectEqual(Failure.other, classify("kex_exchange_identification: read: Connection reset by peer\r\n"));
}

test "input the far side stops taking ends as a stall, not a hang" {
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.SkipZigTest;
    defer for (fds) |fd| net.close(fd);
    try net.setNonBlocking(fds[1]);
    // Nothing reads the other end: the pipe fills, and the write gives up.
    const bytes = try std.testing.allocator.alloc(u8, 1 << 20);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 'x');
    try std.testing.expectError(error.UploadStalled, writeWithin(fds[1], bytes, 50, .{}));
}

test "a bare ssh:HOST is told apart from a staged ssh:HOST:DIR" {
    try std.testing.expectEqualStrings("test-board", bareHost("ssh:test-board").?);
    try std.testing.expectEqualStrings("pi@192.0.2.2", bareHost("ssh:pi@192.0.2.2").?);
    try std.testing.expectEqual(@as(?[]const u8, null), bareHost("ssh:pi:/srv/zzz"));
    try std.testing.expectEqual(@as(?[]const u8, null), bareHost("ssh:pi:"));
    try std.testing.expectEqual(@as(?[]const u8, null), bareHost("ssh:-oProxyCommand=x"));
    try std.testing.expectEqual(@as(?[]const u8, null), bareHost("tcp:7779"));
}

test "hosts that would split or reorder ssh's arguments are refused" {
    try std.testing.expect(validHost("test-board"));
    try std.testing.expect(validHost("bench@192.0.2.10"));
    try std.testing.expect(!validHost(""));
    try std.testing.expect(!validHost("-oProxyCommand=x"));
    try std.testing.expect(!validHost("pi 5"));
    try std.testing.expect(!validHost("pi\n"));
    try std.testing.expect(!validHost("[fe80::1]"));
    // Half of `USER@HOST`, which ssh takes for no host at all.
    try std.testing.expect(!validHost("@pi"));
    try std.testing.expect(!validHost("pi@"));
    // Controls of one byte and of two, up to the first character past them.
    try std.testing.expect(!validHost("pi\x7f"));
    try std.testing.expect(!validHost("pi\u{80}"));
    try std.testing.expect(!validHost("pi\u{9b}2J"));
    try std.testing.expect(!validHost("pi\u{9f}"));
    try std.testing.expect(validHost("pi\u{a0}"));
    try std.testing.expect(validHost("b\u{fc}ro-pi"));
    // Not text, which no JSON string can hold.
    try std.testing.expect(!validHost("pi\x9b2J"));
    try std.testing.expect(!validHost("pi\xc3"));
}

test "the session pair is close-on-exec on both ends" {
    const fds = try sessionPair();
    defer for (fds) |fd| net.close(fd);
    for (fds) |fd| {
        const flags = std.c.fcntl(fd, std.posix.F.GETFD);
        try std.testing.expect(flags != -1);
        try std.testing.expect(flags & std.posix.FD_CLOEXEC != 0);
    }
}

test "closing the bench's end is end-of-input to a child holding the other end" {
    // The child gets the child end as stdin and stdout, as ssh does. Had it
    // inherited the bench's end too, closing that would not reach it, and
    // this `cat` would never see end-of-input.
    const io = std.testing.io;
    const fds = try sessionPair();
    const ours = fds[0];
    var ours_open = true;
    defer if (ours_open) net.close(ours);
    const child_end: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    var child = process.spawn(io, .{
        .argv = &.{"/bin/cat"},
        .stdin = .{ .file = child_end },
        .stdout = .{ .file = child_end },
        .stderr = .pipe,
    }) catch |err| {
        net.close(fds[1]);
        return err;
    };
    net.close(fds[1]);
    defer process.cleanup(&child, io);

    // A round trip first: the child is running and attached.
    _ = try net.write(ours, "ping");
    var echo: [4]u8 = undefined;
    var got: usize = 0;
    while (got < echo.len) got += try std.posix.read(ours, echo[got..]);
    try std.testing.expectEqualStrings("ping", &echo);

    net.close(ours);
    ours_open = false;
    // `cat` exits at end-of-input; its stderr closing is the sign.
    var pfd = [_]std.posix.pollfd{.{ .fd = child.stderr.?.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&pfd, 2000));
    var tail: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try std.posix.read(child.stderr.?.handle, &tail));
    _ = try process.wait(&child, io, .within(2 * std.time.ns_per_s));
}

test "the host is separated from ssh options" {
    setClient(.{ .path = "/usr/bin/ssh", .failure = null });
    defer setClient(.{});
    var buf: Argv = undefined;
    const args = try argv(&buf, "pi", "cmd");
    try std.testing.expectEqualStrings("--", args[args.len - 3]);
    try std.testing.expectEqualStrings("pi", args[args.len - 2]);
    try std.testing.expectEqualStrings("BatchMode=yes", args[3]);
}

// Sessions with a stand-in for ssh: the same supervisor, pair and relay,
// with a local program as the far end, and a faster clock.
const test_timing: Timing = .{
    .heartbeat_interval_ns = 20 * std.time.ns_per_ms,
    .exit_grace_ns = 100 * std.time.ns_per_ms,
    // Longer than `fillUntilStuck`'s quiet spell, so a test fills the
    // session before the rule can end it.
    .input_stall_ns = 1 * std.time.ns_per_s,
};

fn testSession(child_argv: []const []const u8) !net.fd_t {
    return testSessionTimed(child_argv, test_timing);
}

fn testSessionTimed(child_argv: []const []const u8, timing: Timing) !net.fd_t {
    setIo(std.testing.io);
    return startSession(child_argv, timing);
}

fn sendAll(fd: net.fd_t, bytes: []const u8) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        written += net.write(fd, bytes[written..]) catch |err| switch (err) {
            error.WouldBlock => {
                var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
                _ = try std.posix.poll(&pfd, 1000);
                continue;
            },
            else => |e| return e,
        };
    }
}

/// `frame` over and over until nothing more goes in for a while: ssh's pipe,
/// the supervisor's queues and both ends of the pair are full then. One
/// burst is not enough where socket buffers are small (Darwin's are 8 KiB):
/// the supervisor drains it faster than it fills.
fn fillUntilStuck(fd: net.fd_t, frame: []const u8) !void {
    var at: usize = 0;
    var total: usize = 0;
    while (total < 64 * 1024 * 1024) {
        const n = net.write(fd, frame[at..]) catch |err| switch (err) {
            error.WouldBlock => {
                var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
                if (try std.posix.poll(&pfd, 300) == 0) return;
                continue;
            },
            // The session is already over: nothing left to fill.
            error.BrokenPipe, error.ConnectionResetByPeer => return,
            else => |e| return e,
        };
        at = (at + n) % frame.len;
        total += n;
    }
    return error.NeverFilled;
}

/// What the session delivers within `ms`, and whether it ended.
fn readFor(fd: net.fd_t, buf: []u8, ms: i64) !struct { len: usize, ended: bool } {
    var len: usize = 0;
    const deadline_ns = time_compat.nanoTimestamp() + @as(i128, ms) * std.time.ns_per_ms;
    while (len < buf.len) {
        const left_ns = deadline_ns - time_compat.nanoTimestamp();
        if (left_ns <= 0) break;
        var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&pfd, @intCast(@divTrunc(left_ns, std.time.ns_per_ms) + 1)) == 0) break;
        const n = std.posix.read(fd, buf[len..]) catch |err| switch (err) {
            error.WouldBlock => continue,
            // Linux resets a pair whose far end closed with bytes of ours
            // unread: as much an end as end-of-input, and the dashboard
            // treats it as one.
            error.ConnectionResetByPeer => return .{ .len = len, .ended = true },
            else => |e| return e,
        };
        if (n == 0) return .{ .len = len, .ended = true };
        len += n;
    }
    return .{ .len = len, .ended = false };
}

/// The pid a stand-in prints first.
fn readPid(fd: net.fd_t) !std.posix.pid_t {
    var buf: [32]u8 = undefined;
    var len: usize = 0;
    while (std.mem.indexOfScalar(u8, buf[0..len], '\n') == null) {
        const got = try readFor(fd, buf[len .. len + 1], 2000);
        if (got.len == 0) return error.NoPid;
        len += got.len;
    }
    return std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, buf[0..len], " \r\n"), 10);
}

fn goneSoon(pid: std.posix.pid_t) bool {
    const deadline_ns = time_compat.nanoTimestamp() + 3 * std.time.ns_per_s;
    while (time_compat.nanoTimestamp() < deadline_ns) {
        std.posix.kill(pid, @enumFromInt(0)) catch |err| switch (err) {
            error.ProcessNotFound => return true,
            else => {},
        };
        std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    return false;
}

/// Every session a test opened is over before the test returns: the test
/// runner resets its Io between tests, and a supervisor still running on
/// one would outlive what it uses.
fn awaitSessionsEnded() void {
    _ = noSessionsWithin(5_000);
}

fn noSessionsWithin(ms: i64) bool {
    const deadline_ns = time_compat.nanoTimestamp() + @as(i128, ms) * std.time.ns_per_ms;
    while (live_sessions.load(.acquire) > 0) {
        if (time_compat.nanoTimestamp() > deadline_ns) return false;
        std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    return true;
}

test "a session passes the bench's frames to ssh, and ssh's output back, unchanged" {
    defer awaitSessionsEnded();
    const fd = try testSession(&.{"/bin/cat"});
    defer net.close(fd);
    var spec_buf: [proto.max_frame_bytes]u8 align(8) = undefined;
    const spec = try proto.RunSpec.encode(&spec_buf, .{ .model = "/srv/zzz/models/m.gguf", .prompt = "hello", .run_now = true });
    const request: proto.HardwareInfoRequest = .{};
    // A frame cut in two crosses the relay whole.
    try sendAll(fd, spec[0..10]);
    try std.Io.sleep(std.testing.io, .fromMilliseconds(30), .awake);
    try sendAll(fd, spec[10..]);
    try sendAll(fd, std.mem.asBytes(&request));

    var got: [2 * proto.max_frame_bytes]u8 = undefined;
    const read = try readFor(fd, &got, 500);
    // Unarmed, the session adds nothing of its own.
    try std.testing.expectEqual(spec.len + @sizeOf(proto.HardwareInfoRequest), read.len);
    try std.testing.expectEqualSlices(u8, spec, got[0..spec.len]);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&request), got[spec.len..read.len]);
}

test "an armed session puts heartbeats between the bench's frames, never inside one" {
    defer awaitSessionsEnded();
    const fd = try testSession(&.{"/bin/cat"});
    defer net.close(fd);
    armHeartbeat(fd, 4_000);
    var spec_buf: [proto.max_frame_bytes]u8 align(8) = undefined;
    const spec = try proto.RunSpec.encode(&spec_buf, .{ .model = "/srv/zzz/models/m.gguf", .run_now = true });
    // Half a frame, then several heartbeat intervals before the rest.
    try sendAll(fd, spec[0..12]);
    try std.Io.sleep(std.testing.io, .fromMilliseconds(120), .awake);
    try sendAll(fd, spec[12..]);

    var got: [8 * 1024]u8 align(8) = undefined;
    const read = try readFor(fd, &got, 150);
    var at: usize = 0;
    var heartbeats: usize = 0;
    var specs: usize = 0;
    while (at < read.len) {
        const span = switch (proto.frameSpan(got[at..read.len])) {
            .total => |total| total,
            .need_more => break,
            .desync => return error.HeartbeatInsideAFrame,
        };
        if (at + span > read.len) break;
        const frame = got[at..][0..span];
        switch (std.mem.readInt(u32, frame[0..4], .little)) {
            proto.heartbeat_magic => {
                const heartbeat = std.mem.bytesToValue(proto.Heartbeat, frame);
                try std.testing.expectEqual(@as(u32, 4_000), heartbeat.idle_timeout_ms);
                heartbeats += 1;
            },
            proto.run_spec_magic => {
                try std.testing.expectEqualSlices(u8, spec, frame);
                specs += 1;
            },
            else => return error.UnexpectedFrame,
        }
        at += span;
    }
    try std.testing.expectEqual(@as(usize, 1), specs);
    try std.testing.expect(heartbeats >= 3);
}

test "closing the bench's end ends an ssh that ignores both its input and SIGTERM" {
    defer awaitSessionsEnded();
    const fd = try testSession(&.{ "/bin/sh", "-c", "trap '' TERM; echo $$; exec sleep 60" });
    const pid = try readPid(fd);
    errdefer std.posix.kill(pid, .KILL) catch {};
    net.close(fd);
    // Its input ends, then SIGTERM, then SIGKILL, each after a grace.
    try std.testing.expect(goneSoon(pid));
    try std.testing.expect(noSessionsWithin(2_000));
}

test "an ssh that takes none of its input is given up as wedged" {
    defer awaitSessionsEnded();
    // `sleep` never reads its input: the bench's frames fill the pipe, the
    // supervisor's queues and the pair, and the session has to end anyway.
    const fd = try testSession(&.{ "/bin/sh", "-c", "echo $$; exec sleep 60" });
    defer net.close(fd);
    const pid = try readPid(fd);
    errdefer std.posix.kill(pid, .KILL) catch {};
    var spec_buf: [proto.max_frame_bytes]u8 align(8) = undefined;
    const prompt: [proto.RunSpec.max_prompt]u8 = @splat('x');
    const spec = try proto.RunSpec.encode(&spec_buf, .{ .model = "/srv/zzz/models/m.gguf", .prompt = &prompt });
    try fillUntilStuck(fd, spec);
    var got: [16]u8 = undefined;
    try std.testing.expect((try readFor(fd, &got, 3_000)).ended);
    try std.testing.expect(goneSoon(pid));
}

test "closing the bench's end ends ssh even while the relay is backed up" {
    defer awaitSessionsEnded();
    // ssh takes none of its input, so the relay's buffers fill and its end
    // of the pair is no longer read. The bench closing its end still has to
    // be seen, well before the stall rule would end the session anyway.
    var timing = test_timing;
    timing.input_stall_ns = 60 * std.time.ns_per_s;
    const fd = try testSessionTimed(&.{ "/bin/sh", "-c", "echo $$; exec sleep 60" }, timing);
    var open = true;
    defer if (open) net.close(fd);
    const pid = try readPid(fd);
    errdefer std.posix.kill(pid, .KILL) catch {};
    var spec_buf: [proto.max_frame_bytes]u8 align(8) = undefined;
    const prompt: [proto.RunSpec.max_prompt]u8 = @splat('x');
    const spec = try proto.RunSpec.encode(&spec_buf, .{ .model = "/srv/zzz/models/m.gguf", .prompt = &prompt });
    try fillUntilStuck(fd, spec);
    net.close(fd);
    open = false;
    try std.testing.expect(goneSoon(pid));
}

test "ssh leaving ends the session at the bench" {
    defer awaitSessionsEnded();
    const fd = try testSession(&.{ "/bin/sh", "-c", "exit 3" });
    defer net.close(fd);
    var got: [16]u8 = undefined;
    const read = try readFor(fd, &got, 2_000);
    try std.testing.expect(read.ended);
    try std.testing.expectEqual(@as(usize, 0), read.len);
}

test "the bench's exit ends every session still open" {
    defer awaitSessionsEnded();
    const first = try testSession(&.{ "/bin/sh", "-c", "echo $$; exec cat" });
    defer net.close(first);
    const second = try testSession(&.{ "/bin/sh", "-c", "echo $$; exec cat" });
    defer net.close(second);
    const pids = [_]std.posix.pid_t{ try readPid(first), try readPid(second) };
    errdefer for (pids) |pid| std.posix.kill(pid, .KILL) catch {};

    shutdownAll(2 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u32, 0), live_sessions.load(.acquire));
    for (pids) |pid| try std.testing.expect(goneSoon(pid));
    var got: [16]u8 = undefined;
    try std.testing.expect((try readFor(first, &got, 1_000)).ended);
    try std.testing.expect((try readFor(second, &got, 1_000)).ended);
}

test "a heartbeat with no room to queue is skipped, not retried in a spin" {
    var supervisor: Supervisor = .{ .bench_fd = -1, .relay_fd = -1, .child = undefined, .original_pid = -1, .io = std.testing.io, .timing = test_timing };
    supervisor.heartbeat_ms.store(4_000, .release);
    // ssh is taking nothing, and the queue is full.
    supervisor.out_end = supervisor.out.len;
    supervisor.heartbeat();
    try std.testing.expectEqual(supervisor.out.len, supervisor.out_end);
    // The next beat is an interval away, so the loop waits instead of
    // trying again at once.
    try std.testing.expect(supervisor.next_heartbeat_ns > time_compat.nanoTimestamp());
    try std.testing.expect(supervisor.waitMs() > 0);
}

test "the latest session given a number is the one armed through it" {
    setIo(std.testing.io);
    // A number the bench closed may come back for the next session before
    // the first one's supervisor has noticed.
    var earlier: Supervisor = .{ .bench_fd = 77, .relay_fd = -1, .child = undefined, .original_pid = -1, .io = std.testing.io, .timing = test_timing };
    var later: Supervisor = .{ .bench_fd = 77, .relay_fd = -1, .child = undefined, .original_pid = -1, .io = std.testing.io, .timing = test_timing };
    try register(&earlier);
    defer unregister(&earlier);
    try register(&later);
    defer unregister(&later);
    armHeartbeat(77, 9_000);
    try std.testing.expectEqual(@as(u32, 9_000), later.heartbeat_ms.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), earlier.heartbeat_ms.load(.acquire));
}

test "production helper and session execute identical SSH policy arguments" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "ssh", .{ .permissions = .fromMode(0o700) });
    try file.writeStreamingAll(io, "#!/bin/sh\nprintf '<%s>\\n' \"$@\"\n");
    file.close(io);
    const path = try tmp.dir.realPathFileAlloc(io, "ssh", gpa);
    defer gpa.free(path);
    setIo(io);
    setClient(.{ .path = path, .failure = null });
    defer setClient(.{});
    const helper = try run(gpa, io, "pi", "helper-command", .{ .timeout_s = 2 });
    defer helper.deinit(gpa);
    try std.testing.expect(helper.succeeded());
    const fd = try connect("ssh:pi:/a directory");
    defer net.close(fd);
    defer shutdownAll(5 * std.time.ns_per_s);
    var bytes: [4096]u8 = undefined;
    const got = try readFor(fd, &bytes, 2000);
    const marker_at = std.mem.indexOf(u8, helper.stdout, "<-->\n") orelse return error.PolicyNotWritten;
    try std.testing.expect(got.len >= marker_at);
    try std.testing.expectEqualStrings(helper.stdout[0..marker_at], bytes[0..marker_at]);
    for (ssh_client.policy) |option| try std.testing.expect(std.mem.indexOf(u8, helper.stdout, option) != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes[0..got.len], "<'/a directory'/zzzprobe") != null);
}

test "commands and sessions both start ssh with the askpass route" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "ssh", .{ .permissions = .fromMode(0o700) });
    try file.writeStreamingAll(io, "#!/bin/sh\nprintf '%s|%s|%s\\n' \"$SSH_ASKPASS_REQUIRE\" \"$" ++ ssh_askpass.mode_variable ++ "\" \"$SSH_ASKPASS\"\n");
    file.close(io);
    const path = try tmp.dir.realPathFileAlloc(io, "ssh", gpa);
    defer gpa.free(path);
    var base: std.process.Environ.Map = .init(gpa);
    defer base.deinit();
    try base.put("PATH", "/usr/bin:/bin");
    var guarded = try ssh_askpass.guarded(gpa, &base, "/opt/zzzbench/zzzbench");
    defer guarded.deinit();
    setIo(io);
    setClient(.{ .path = path, .failure = null });
    defer setClient(.{});
    setEnviron(&guarded);
    defer setEnviron(null);
    const expected = "force|deny|/opt/zzzbench/zzzbench\n";
    const helper = try run(gpa, io, "pi", "true", .{ .timeout_s = 2 });
    defer helper.deinit(gpa);
    try std.testing.expectEqualStrings(expected, helper.stdout);
    const fd = try connect("ssh:pi:/srv/zzz");
    defer net.close(fd);
    defer shutdownAll(5 * std.time.ns_per_s);
    var bytes: [256]u8 = undefined;
    const got = try readFor(fd, &bytes, 2000);
    try std.testing.expectEqualStrings(expected, bytes[0..got.len]);
}

test "helper absolute deadline and cancellation also bound an upload" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ssh = try tmp.dir.createFile(io, "ssh", .{ .permissions = .fromMode(0o700) });
    try ssh.writeStreamingAll(io, "#!/bin/sh\ntrap '' TERM\nexec sleep 30\n");
    ssh.close(io);
    const path = try tmp.dir.realPathFileAlloc(io, "ssh", gpa);
    defer gpa.free(path);
    const payload = try tmp.dir.createFile(io, "payload", .{ .read = true });
    defer payload.close(io);
    const block = [_]u8{'x'} ** (1024 * 1024);
    try payload.writePositionalAll(io, &block, 0);
    setClient(.{ .path = path, .failure = null });
    defer setClient(.{});
    const before = time_compat.nanoTimestamp();
    try std.testing.expectError(error.Timeout, run(gpa, io, "pi", "true", .{
        .timeout_s = 300,
        .input = .{ .file = payload },
        .limits = .{ .deadline_ns = before + 150 * std.time.ns_per_ms },
    }));
    try std.testing.expect(time_compat.nanoTimestamp() - before < 2 * std.time.ns_per_s);
    var cancelled: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.Interrupted, run(gpa, io, "pi", "true", .{ .timeout_s = 300, .limits = .{ .interrupted = &cancelled } }));
}
