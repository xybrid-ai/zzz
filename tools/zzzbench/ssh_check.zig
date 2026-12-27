//! The SSH lifecycle diagnostic. Remote mutations are confined to a randomly
//! named, owner-marked directory; every signal checks a recorded process birth.
const std = @import("std");
const net = @import("net_compat");
const contract = @import("engine_contract");
const transport = @import("ssh_transport.zig");
const client = @import("ssh_client.zig");
const process = @import("process.zig");
const fixtures = @import("ssh_check_fixtures.zig");
const reports = @import("ssh_check_report.zig");
const worker = @import("ssh_check_worker.zig");
const stop = @import("ssh_check_stop.zig");
const bundle = @import("bundle.zig");
const store = @import("ssh_store.zig");
const tty = @import("tty.zig");

/// On top of each production limit: observing the host over a fresh SSH
/// connection, and ordinary scheduling on the test LAN.
const allowance_ms: u32 = 2000;
/// The probe's heartbeat limit, counted from the last heartbeat sent.
const heartbeat_bound_ms = transport.heartbeat_idle_ms + allowance_ms;
/// Past the bench's own silence limit: a session alive this long was kept
/// alive by its heartbeats alone.
const healthy_bound_ms = @as(u32, @intCast(@divTrunc(transport.silence_ns, std.time.ns_per_ms))) + allowance_ms;
/// The probe's bounded `bench-info` identity check at startup.
const startup_bound_ms: u32 = contract.info_timeout_s * std.time.ms_per_s + allowance_ms;
const deadline_bound_ms = worker.exec_deadline_ms + allowance_ms;

const Fault = enum { close, kill_ssh, stop_ssh, stop_worker, kill_probe, slow, blocked, healthy, startup_timeout, startup_close, deadline, crash, repeat };
const Spec = struct {
    id: []const u8,
    mode: worker.Mode,
    fault: Fault,
    bound_ms: u32 = allowance_ms,
    /// The whole case, worker start and cleanup included.
    budget_s: u32 = 30,
};
const specs = [_]Spec{
    .{ .id = "close-exec", .mode = .quiet, .fault = .close },
    .{ .id = "close-engine", .mode = .engine, .fault = .close },
    .{ .id = "kill-local-ssh", .mode = .quiet, .fault = .kill_ssh },
    .{ .id = "invalid-directory", .mode = .bad_dir, .fault = .close },
    .{ .id = "invalid-format", .mode = .bad_format, .fault = .close },
    .{ .id = "term-ignored", .mode = .ignore, .fault = .close },
    .{ .id = "forked-children", .mode = .fork, .fault = .close },
    .{ .id = "stopped-ssh", .mode = .quiet, .fault = .stop_ssh, .bound_ms = heartbeat_bound_ms, .budget_s = 45 },
    .{ .id = "stopped-worker", .mode = .quiet, .fault = .stop_worker, .bound_ms = heartbeat_bound_ms, .budget_s = 45 },
    .{ .id = "crashed-probe-exec", .mode = .quiet, .fault = .kill_probe },
    .{ .id = "crashed-probe-engine", .mode = .engine, .fault = .kill_probe },
    .{ .id = "slow-reader", .mode = .flood, .fault = .slow, .bound_ms = heartbeat_bound_ms, .budget_s = 45 },
    .{ .id = "blocked-reader", .mode = .flood, .fault = .blocked, .bound_ms = heartbeat_bound_ms, .budget_s = 45 },
    .{ .id = "healthy-heartbeats", .mode = .quiet, .fault = .healthy, .bound_ms = healthy_bound_ms, .budget_s = 45 },
    .{ .id = "startup-timeout", .mode = .startup, .fault = .startup_timeout, .bound_ms = startup_bound_ms, .budget_s = 45 },
    .{ .id = "startup-disconnect", .mode = .startup, .fault = .startup_close },
    .{ .id = "startup-fork-timeout", .mode = .startup_fork, .fault = .startup_timeout, .bound_ms = startup_bound_ms, .budget_s = 45 },
    .{ .id = "startup-fork-disconnect", .mode = .startup_fork, .fault = .startup_close },
    .{ .id = "exec-deadline", .mode = .deadline, .fault = .deadline, .bound_ms = deadline_bound_ms },
    .{ .id = "repeated-connections", .mode = .quiet, .fault = .repeat },
    .{ .id = "crashed-worker", .mode = .quiet, .fault = .crash },
};

/// The control script's actions. The cleanup ones run past the check's
/// deadline and an interrupt, which both end in them.
const Action = enum {
    init,
    prepare,
    reset,
    release,
    status,
    kill_probe,
    cleanup,
    remove,

    fn recovery(self: Action) bool {
        return self == .cleanup or self == .remove;
    }
};

const Context = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    host: []const u8,
    token: []const u8,
    exe: []const u8,
    end_ns: i128,

    fn control(self: Context, action: Action, dir: []const u8, extra: []const []const u8) ![]const u8 {
        if (!action.recovery()) {
            try stop.check();
            if (process.now() >= self.end_ns) return error.CheckDeadline;
        }
        var command: std.Io.Writer.Allocating = .init(self.gpa);
        defer command.deinit();
        self.writeControl(&command.writer, action, dir, extra) catch |err| switch (err) {
            // The only way growing memory fails to take a write.
            error.WriteFailed => return error.OutOfMemory,
        };
        const result = try transport.run(self.gpa, self.io, self.host, command.written(), .{
            .timeout_s = store.query_timeout_s,
            .limits = if (action.recovery()) .{} else .{ .deadline_ns = self.end_ns, .interrupted = &stop.interrupted },
        });
        defer result.deinit(self.gpa);
        if (result.sshFailure()) |failure| {
            // Keep OpenSSH's explanation (for example an unsupported option)
            // on stderr while stdout remains the structured report.
            const stderr = std.mem.trim(u8, result.stderr, " \t\r\n");
            const last = if (std.mem.lastIndexOfScalar(u8, stderr, '\n')) |at| stderr[at + 1 ..] else stderr;
            tty.diag("zzzbench ssh check: {f}: {f}\n", .{ tty.safe(self.host), tty.quoted(last, 160) });
            return switch (failure) {
                .auth, .password => error.SshAuthenticationFailed,
                .new_host_key, .host_key_changed => error.SshHostKeyFailed,
                .unresolved => error.SshHostUnresolved,
                .no_answer => error.SshHostUnreachable,
                .other => error.SshFailed,
            };
        }
        // Text before the marker is a login script talking; no marker at all
        // is a shell that never ran the script. Neither can carry the check.
        store.expectQuietShell(result.stdout) catch return error.SshShellOutput;
        if (!result.succeeded()) {
            if (result.term == .exited) switch (result.term.exited) {
                fixtures.exit_arch => return error.UnsupportedLinuxArchitecture,
                fixtures.exit_procfs => return error.ProcfsUnavailable,
                fixtures.exit_tool => return error.RequiredToolMissing,
                else => {},
            };
            return error.CheckControlFailed;
        }
        return self.arena.dupe(u8, result.stdout[store.marker.len + 1 ..]);
    }

    fn writeControl(self: Context, writer: *std.Io.Writer, action: Action, dir: []const u8, extra: []const []const u8) !void {
        try writer.writeAll("sh -c ");
        try transport.writeQuoted(writer, fixtures.control);
        try writer.writeAll(" sh");
        for ([_][]const u8{ @tagName(action), self.token, dir }) |arg| {
            try writer.writeByte(' ');
            try transport.writeQuoted(writer, arg);
        }
        for (extra) |arg| {
            try writer.writeByte(' ');
            try transport.writeQuoted(writer, arg);
        }
    }
};

pub fn run(init: std.process.Init, host: []const u8, json: bool) !u8 {
    stop.install();
    const arena = init.arena.allocator();
    const info = transport.clientInfo();
    var report: reports.Report = .{ .host = host, .client_path = info.path, .client_version = info.version };
    var rows: std.ArrayList(reports.Case) = .empty;
    var token_bytes: [16]u8 = undefined;
    try init.io.randomSecure(&token_bytes);
    const token = std.fmt.bytesToHex(token_bytes, .lower);
    report.run_token = &token;
    const exe = try std.process.executablePathAlloc(init.io, arena);
    const ctx: Context = .{ .gpa = init.gpa, .arena = arena, .io = init.io, .host = host, .token = &token, .exe = exe, .end_ns = process.now() + 600 * std.time.ns_per_s };
    perform(ctx, init.environ_map, &report, &rows) catch |err| {
        report.prerequisite_error = client.hint(err) orelse @errorName(err);
    };
    report.cases = rows.items;
    const remote_clean = if (report.directory.len == 0)
        !report.remote_setup_attempted
    else if (ctx.control(.remove, report.directory, &.{})) |_| true else |_| false;
    const cases_clean = for (rows.items) |row| {
        if (!row.cleanup_verified) break false;
    } else true;
    report.cleanup_verified = remote_clean and cases_clean and !process.cleanup_unverified.load(.acquire);
    report.interrupted = stop.interrupted.load(.acquire);
    try print(init.io, report, json);
    return report.exitCode();
}

/// Fails with what kept stdout from taking the report, such as a full disk.
fn print(io: std.Io, report: reports.Report, json: bool) std.Io.File.Writer.Error!void {
    var buffer: [4096]u8 = undefined;
    var stdout = tty.output(io, &buffer);
    report.write(&stdout.interface, json) catch return stdout.err.?;
    stdout.interface.flush() catch return stdout.err.?;
}

fn perform(ctx: Context, env: *const std.process.Environ.Map, report: *reports.Report, rows: *std.ArrayList(reports.Case)) !void {
    if (transport.clientInfo().failure) |err| return err;
    const reply = ctx.control(.init, "", &.{}) catch |err| {
        // These fail before the script's mktemp: nothing was made to remove.
        report.remote_setup_attempted = switch (err) {
            error.SshAuthenticationFailed,
            error.SshHostKeyFailed,
            error.SshHostUnresolved,
            error.UnsupportedLinuxArchitecture,
            error.ProcfsUnavailable,
            error.RequiredToolMissing,
            => false,
            else => true,
        };
        return err;
    };
    report.remote_setup_attempted = true;
    var lines = std.mem.splitScalar(u8, reply, '\n');
    const dir = lines.next() orelse return error.BadCheckDirectory;
    if (!validDirectory(dir)) return error.BadCheckDirectory;
    report.directory = dir;
    report.remote_identity = lines.next() orelse return error.BadHostIdentity;
    try stage(ctx, env, report);
    for (specs) |spec| {
        try stop.check();
        var row: reports.Case = .{ .id = spec.id, .status = .inconclusive, .deadline_ms = spec.bound_ms };
        const case_dir = try std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{ dir, spec.id });
        _ = try ctx.control(.prepare, dir, &.{ spec.id, @tagName(spec.mode) });
        var prerequisite: ?error{ HeartbeatUnsupported, ExecUnsupported } = null;
        scenario(ctx, case_dir, spec, report, &row) catch |err| {
            if (row.detail.len == 0) row.detail = @errorName(err);
            row.status = .inconclusive;
            // Without heartbeats or exec, no later case can complete either.
            switch (err) {
                error.HeartbeatUnsupported, error.ExecUnsupported => |e| prerequisite = e,
                else => {},
            }
        };
        const cleanup_started = process.now();
        row.remote_cleanup_verified = if (ctx.control(.cleanup, case_dir, &.{})) |_| true else |_| false;
        row.remote_cleanup_ms = elapsed(cleanup_started);
        row.cleanup_verified = row.local_cleanup_verified and row.remote_cleanup_verified;
        // Unverified cleanup leaves a pass unproven; a failure stays a failure.
        if (!row.cleanup_verified and row.status == .pass) {
            row.status = .inconclusive;
            row.detail = if (row.local_cleanup_verified) "remote cleanup could not be verified" else "local worker or SSH cleanup could not be verified";
        }
        try rows.append(ctx.arena, row);
        tty.diag("zzzbench ssh check: {s}: {s} {f}\n", .{ spec.id, @tagName(row.status), tty.safe(row.detail) });
        if (prerequisite) |err| return err;
    }
}

fn validDirectory(dir: []const u8) bool {
    if (dir.len == 0 or dir[0] != '/' or dir.len > 2048 or std.mem.indexOf(u8, dir, "/../") != null) return false;
    for (dir) |c| if (c < ' ' or c == 127) return false;
    const base = std.fs.path.basename(dir);
    const prefix = "zzzbench-ssh-check.";
    if (!std.mem.startsWith(u8, base, prefix) or base.len != prefix.len + 10) return false;
    for (base[prefix.len..]) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    return true;
}

fn stage(ctx: Context, env: *const std.process.Environ.Map, report: *reports.Report) !void {
    const probe = try bundle.supplied(ctx.gpa, ctx.io, ctx.exe, .probe, .baseline, bundle.linux_overrides);
    defer ctx.gpa.free(probe);
    const digest = try bundle.sha256File(ctx.io, probe);
    report.probe_sha256 = try ctx.arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
    const limits: transport.Limits = .{ .deadline_ns = @min(ctx.end_ns, process.now() + 60 * std.time.ns_per_s), .interrupted = &stop.interrupted };
    try store.stage(ctx.gpa, ctx.io, ctx.host, report.directory, "probe.bin", probe, digest, .executable, null, limits);
    // `stage` uploads from a file, so the embedded fixtures pass through a
    // private local directory on their way, which holds nothing else.
    const local = try std.fmt.allocPrint(ctx.arena, "{s}/zzzbench-ssh-check.local.{s}", .{ env.get("TMPDIR") orelse "/tmp", ctx.token });
    try std.Io.Dir.cwd().createDir(ctx.io, local, .fromMode(0o700));
    defer std.Io.Dir.cwd().deleteTree(ctx.io, local) catch {};
    var local_dir = try std.Io.Dir.cwd().openDir(ctx.io, local, .{});
    defer local_dir.close(ctx.io);
    for (fixtures.files) |file| {
        try local_dir.writeFile(ctx.io, .{ .sub_path = file.name, .data = file.data });
        var hash: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(file.data, &hash, .{});
        const path = try std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{ local, file.name });
        try store.stage(ctx.gpa, ctx.io, ctx.host, report.directory, file.name, path, hash, .executable, null, limits);
    }
}

/// One case: a worker holding a live session, one injected fault, and the
/// host observed until the bound. The verdict lands in `row`; an error means
/// the case could not run as designed.
fn scenario(parent: Context, dir: []const u8, spec: Spec, report: *reports.Report, row: *reports.Case) !void {
    var ctx = parent;
    ctx.end_ns = @min(ctx.end_ns, process.now() + @as(i128, spec.budget_s) * std.time.ns_per_s);
    var driver = try Driver.start(ctx, dir, spec.mode, row);
    if (driver.caps != 0) report.capabilities = driver.caps;
    const passed = exercise(ctx, &driver, dir, spec, row) catch |err| {
        driver.finishInto(ctx, row);
        return err;
    };
    driver.finishInto(ctx, row);
    if (spec.fault == .repeat and passed) repeat(ctx, dir, row) catch |err| {
        row.local_cleanup_verified = false;
        return err;
    };
}

/// Inject the case's fault into a ready session and watch the host until the
/// bound: whether the required process state was observed in time.
fn exercise(ctx: Context, driver: *Driver, dir: []const u8, spec: Spec, row: *reports.Case) !bool {
    row.processes_before = try ready(ctx, dir, spec.mode.rejected());
    const started = try inject(ctx, driver, dir, spec.fault);
    const until = started + @as(i128, spec.bound_ms) * std.time.ns_per_ms;
    var observed: []const u8 = "";
    const passed = while (process.now() < until) {
        observed = try ctx.control(.status, dir, &.{});
        const host: Observed = .parse(observed);
        if (spec.fault == .healthy) {
            // The session itself, not only its workload, has to last.
            if (!host.probe or !host.work) break false;
        } else if (!host.alive(spec.fault == .deadline)) break process.now() <= until;
        try std.Io.sleep(ctx.io, .fromMilliseconds(if (spec.fault == .healthy) 500 else 50), .awake);
    } else spec.fault == .healthy;
    row.elapsed_ms = elapsed(started);
    row.processes_at_assertion = observed;
    row.status = if (passed) .pass else .fail;
    row.detail = if (passed) "required process state observed" else try std.fmt.allocPrint(ctx.arena, "deadline/state failure; observed: {s}", .{observed});
    return passed;
}

/// Inject `fault` and return when it happened, which the bound counts from.
fn inject(ctx: Context, driver: *Driver, dir: []const u8, fault: Fault) !i128 {
    const at = process.now();
    switch (fault) {
        .close, .startup_close, .repeat => try driver.close(ctx),
        .kill_ssh => _ = try driver.command(ctx, .kill_ssh),
        .stop_ssh => _ = try driver.command(ctx, .stop_ssh),
        .healthy => _ = try driver.command(ctx, .healthy),
        .stop_worker => try std.posix.kill(driver.child.id.?, .STOP),
        .crash => try std.posix.kill(driver.child.id.?, .KILL),
        .kill_probe => _ = try ctx.control(.kill_probe, dir, &.{}),
        // From the last heartbeat queued before the pause: the probe's limit
        // runs from the last one it heard.
        .slow, .blocked => {
            const last_heartbeat = try driver.command(ctx, if (fault == .slow) .slow else .blocked);
            if (last_heartbeat == 0) return error.HeartbeatNotSent;
            _ = try ctx.control(.release, dir, &.{});
            return last_heartbeat;
        },
        // From the request whose limit the probe is meant to keep.
        .startup_timeout, .deadline => return driver.request_ns,
    }
    return at;
}

fn elapsed(started: i128) u64 {
    return @intCast(@max(0, @divTrunc(process.now() - started, std.time.ns_per_ms)));
}

/// Three more sessions on the same case, each started and finished in turn:
/// launches and teardowns must not pile up.
fn repeat(ctx: Context, dir: []const u8, row: *reports.Case) !void {
    for (0..3) |iteration| {
        // Reset readiness only after the previous session's recorded processes
        // are gone, so an old marker cannot stand in for the new workload.
        _ = try ctx.control(.reset, dir, &.{});
        var scratch: reports.Case = .{ .id = "repeat", .status = .inconclusive };
        var driver = try Driver.start(ctx, dir, .quiet, &scratch);
        const passed = exercise(ctx, &driver, dir, .{ .id = "repeat", .mode = .quiet, .fault = .close }, &scratch) catch |err| {
            driver.finishInto(ctx, &scratch);
            return err;
        };
        driver.finishInto(ctx, &scratch);
        row.local_cleanup_verified = row.local_cleanup_verified and scratch.local_cleanup_verified;
        row.local_cleanup_ms += scratch.local_cleanup_ms;
        row.elapsed_ms = @max(row.elapsed_ms, scratch.elapsed_ms);
        row.processes_before = try std.fmt.allocPrint(ctx.arena, "{s}\nrepeat {d}:\n{s}", .{ row.processes_before, iteration + 1, scratch.processes_before });
        row.processes_at_assertion = try std.fmt.allocPrint(ctx.arena, "{s}\nrepeat {d}:\n{s}", .{ row.processes_at_assertion, iteration + 1, scratch.processes_at_assertion });
        if (!passed) {
            row.status = .fail;
            row.detail = try std.fmt.allocPrint(ctx.arena, "repeat {d}: {s}", .{ iteration + 1, scratch.detail });
            return;
        }
        if (!scratch.local_cleanup_verified) return error.LocalCleanupUnverified;
    }
}

const Driver = struct {
    child: std.process.Child,
    ssh_pid: std.posix.pid_t,
    caps: u8,
    request_ns: i128,

    fn start(ctx: Context, dir: []const u8, mode: worker.Mode, row: *reports.Case) !Driver {
        var child = try process.spawn(ctx.io, .{
            .argv = &.{ ctx.exe, worker.flag, transport.clientInfo().path, ctx.host, dir, @tagName(mode) },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
        });
        errdefer endStarting(ctx, &child, row);
        var buf: [256]u8 = undefined;
        const greeting = try readLine(child.stdout.?.handle, &buf, @min(ctx.end_ns, process.now() + 12 * std.time.ns_per_s));
        // A worker that stopped first says why, and whether its cleanup held.
        if (std.mem.startsWith(u8, greeting, "error ")) {
            const reason = greeting["error ".len..];
            row.detail = try ctx.arena.dupe(u8, reason);
            _ = try process.wait(&child, ctx.io, .within(2 * std.time.ns_per_s));
            row.local_cleanup_verified = std.mem.endsWith(u8, reason, " clean");
            return workerError(reason);
        }
        var fields = std.mem.tokenizeScalar(u8, greeting, ' ');
        if (!std.mem.eql(u8, fields.next() orelse "", "ready")) return error.WorkerNotReady;
        const caps = try std.fmt.parseInt(u8, fields.next() orelse "", 10);
        const pid = try std.fmt.parseInt(std.posix.pid_t, fields.next() orelse "", 10);
        const request_ns = try std.fmt.parseInt(i128, fields.next() orelse "", 10);
        if (pid <= 1) return error.BadWorkerIdentity;
        return .{ .child = child, .ssh_pid = pid, .caps = caps, .request_ns = request_ns };
    }

    /// Before `ready` supplies the SSH pid, the worker is its only owner. Let
    /// its bounded startup unwind and read its own cleanup proof before
    /// escalating; killing it after a helper's short grace would orphan SSH.
    fn endStarting(ctx: Context, child: *std.process.Child, row: *reports.Case) void {
        defer process.cleanup(child, ctx.io);
        const pid = child.id orelse return;
        std.posix.kill(pid, .CONT) catch {};
        std.posix.kill(pid, .TERM) catch {};
        _ = process.wait(child, ctx.io, .within(@as(i128, worker.startup_cleanup_ms) * std.time.ns_per_ms)) catch return;
        if (child.stdout) |stdout| {
            net.setNonBlocking(stdout.handle) catch return;
            var bytes: [512]u8 = undefined;
            const n = std.posix.read(stdout.handle, &bytes) catch return;
            row.local_cleanup_verified = std.mem.endsWith(u8, bytes[0..n], " clean\n");
        }
    }

    /// Send `command`; the worker answers with the time of the session's last
    /// heartbeat, 0 before its first.
    fn command(self: *Driver, ctx: Context, cmd: worker.Command) !i128 {
        try self.child.stdin.?.writeStreamingAll(ctx.io, &.{@intFromEnum(cmd)});
        var buf: [256]u8 = undefined;
        const ack = try readLine(self.child.stdout.?.handle, &buf, @min(ctx.end_ns, process.now() + 2 * std.time.ns_per_s));
        if (!std.mem.startsWith(u8, ack, "ack ")) return error.BadWorkerReply;
        return std.fmt.parseInt(i128, ack["ack ".len..], 10);
    }

    /// Have the worker end its session; it acknowledges nothing.
    fn close(self: *Driver, ctx: Context) !void {
        try self.child.stdin.?.writeStreamingAll(ctx.io, &.{@intFromEnum(worker.Command.close)});
    }

    /// End the worker and its ssh, and whether both are verifiably gone. A
    /// stopped worker is continued first, so it can hear `close`.
    fn finish(self: *Driver, ctx: Context) bool {
        if (self.child.id) |pid| std.posix.kill(pid, .CONT) catch {};
        if (self.child.stdin) |stdin| {
            stdin.writeStreamingAll(ctx.io, &.{@intFromEnum(worker.Command.close)}) catch {};
            stdin.close(ctx.io);
            self.child.stdin = null;
        }
        if (self.child.id != null) {
            if (process.wait(&self.child, ctx.io, .within(6 * std.time.ns_per_s))) |_| {} else |_| process.cleanup(&self.child, ctx.io);
        }
        process.closePipes(&self.child, ctx.io);
        return self.child.id == null and goneWithin(ctx.io, self.ssh_pid, std.time.ns_per_s);
    }

    fn finishInto(self: *Driver, ctx: Context, row: *reports.Case) void {
        const started = process.now();
        row.local_cleanup_verified = self.finish(ctx);
        row.local_cleanup_ms = elapsed(started);
    }
};

/// The worker's own reason for stopping, as an error the check acts on.
fn workerError(reason: []const u8) error{ HeartbeatUnsupported, ExecUnsupported, DeviceBusy, WorkerNotReady } {
    const name = reason[0 .. std.mem.indexOfScalar(u8, reason, ' ') orelse reason.len];
    inline for (.{ error.HeartbeatUnsupported, error.ExecUnsupported, error.DeviceBusy }) |known| {
        if (std.mem.eql(u8, name, @errorName(known))) return known;
    }
    return error.WorkerNotReady;
}

/// Whether `pid` disappears within `timeout_ns`. For the worker's ssh, which
/// the worker or init reaps, never this process.
fn goneWithin(io: std.Io, pid: std.posix.pid_t, timeout_ns: i128) bool {
    const deadline = process.now() + timeout_ns;
    while (true) {
        std.posix.kill(pid, @enumFromInt(0)) catch |err| if (err == error.ProcessNotFound) return true;
        if (process.now() >= deadline) return false;
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }
}

fn readLine(fd: std.posix.fd_t, buf: []u8, deadline: i128) ![]const u8 {
    var used: usize = 0;
    while (used < buf.len and process.now() < deadline) {
        try stop.check();
        var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const remaining_ms = @max(1, @divTrunc(deadline - process.now(), std.time.ns_per_ms));
        if (try std.posix.poll(&pfd, @intCast(@min(100, remaining_ms))) == 0) continue;
        const n = try std.posix.read(fd, buf[used .. used + 1]);
        if (n == 0) return error.WorkerExited;
        if (buf[used] == '\n') return buf[0..used];
        used += n;
    }
    return error.WorkerTimeout;
}

/// What a `status` reply says about a case's recorded processes, zombies
/// included.
const Observed = struct {
    probe: bool = false,
    work: bool = false,
    ready: bool = false,

    fn parse(text: []const u8) Observed {
        var seen: Observed = .{};
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            if (std.mem.eql(u8, line, "READY")) {
                seen.ready = true;
            } else if (std.mem.startsWith(u8, line, "probe ")) {
                seen.probe = true;
            } else {
                seen.work = true;
            }
        }
        return seen;
    }

    /// Anything recorded still exists; with `work_only`, besides the probe.
    fn alive(self: Observed, work_only: bool) bool {
        return self.work or (self.probe and !work_only);
    }
};

/// Until the probe is up and, unless the exec is meant to be refused, the
/// fixture has recorded itself: the processes recorded by then.
fn ready(ctx: Context, dir: []const u8, rejected: bool) ![]const u8 {
    const deadline = process.now() + 3 * std.time.ns_per_s;
    while (process.now() < deadline) {
        const status = try ctx.control(.status, dir, &.{});
        const host: Observed = .parse(status);
        if (host.probe and (rejected or (host.ready and host.work))) return status;
        try std.Io.sleep(ctx.io, .fromMilliseconds(30), .awake);
    }
    return error.FixtureNotReady;
}

test "ownership directory validation refuses control bytes and traversal" {
    try std.testing.expect(validDirectory("/tmp/zzzbench-ssh-check.012345abcd"));
    try std.testing.expect(validDirectory("/some dir/zzzbench-ssh-check.ABCDEF0123"));
    for ([_][]const u8{ "/tmp", "/tmp/zzzbench-ssh-check.*", "relative/zzzbench-ssh-check.012345abcd", "/tmp/../zzzbench-ssh-check.012345abcd", "/tmp/zzzbench-ssh-check.012345abc\n" }) |path| try std.testing.expect(!validDirectory(path));
}

test "process evidence includes zombies but can exclude the still live probe" {
    try std.testing.expect(!Observed.parse("READY\n").alive(false));
    try std.testing.expect(Observed.parse("child 42 42 123 Z\nREADY\n").alive(true));
    try std.testing.expect(!Observed.parse("probe 40 39 100 S\nREADY\n").alive(true));
    try std.testing.expect(Observed.parse("probe 40 39 100 S\n").alive(false));
    // A workload outliving its session is not a healthy session.
    try std.testing.expect(!Observed.parse("child 42 42 123 S\nREADY\n").probe);
}

test "a worker's reason maps to the errors the check acts on" {
    try std.testing.expectEqual(error.HeartbeatUnsupported, workerError("HeartbeatUnsupported clean"));
    try std.testing.expectEqual(error.DeviceBusy, workerError("DeviceBusy unverified"));
    try std.testing.expectEqual(error.WorkerNotReady, workerError("ConnectionRefused clean"));
}

test "repeated connections fail for remote survivors despite successful local cleanup" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const scripts = [_]struct { name: []const u8, body: []const u8 }{
        .{ .name = "worker", .body =
        \\#!/bin/sh
        \\printf 'ready 8 %s 0\n' "$$"
        \\while IFS= read -r line; do :; done
        },
        .{ .name = "ssh", .body =
        \\#!/bin/sh
        \\for command do :; done
        \\printf 'zzzbench-ssh-1\n'
        \\case "$command" in
        \\    *" sh 'status' "*) printf 'probe 41 40 100 S\nchild 42 42 101 S\nREADY\n' ;;
        \\    *" sh 'reset' "*) ;;
        \\    *) exit 9 ;;
        \\esac
        },
    };
    for (scripts) |script| {
        const file = try tmp.dir.createFile(io, script.name, .{ .permissions = .fromMode(0o700) });
        defer file.close(io);
        try file.writeStreamingAll(io, script.body);
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    const fake_ssh = try tmp.dir.realPathFileAlloc(io, "ssh", arena.allocator());
    const fake_worker = try tmp.dir.realPathFileAlloc(io, "worker", arena.allocator());
    const previous_client = transport.clientInfo();
    transport.setClient(.{ .path = fake_ssh, .failure = null });
    defer transport.setClient(previous_client);
    const previous_interrupt = stop.interrupted.swap(false, .acq_rel);
    defer stop.interrupted.store(previous_interrupt, .release);
    const ctx: Context = .{
        .gpa = gpa,
        .arena = arena.allocator(),
        .io = io,
        .host = "checker-fixture",
        .token = "0123456789abcdef0123456789abcdef",
        .exe = fake_worker,
        .end_ns = process.now() + 10 * std.time.ns_per_s,
    };
    // The first connection passed. Later workers exit and are reaped, but
    // every status reply still shows remote processes. These are text-only
    // identities: the fake helper never runs the control script or sends SSH.
    var row: reports.Case = .{ .id = "repeated-connections", .status = .pass, .local_cleanup_verified = true };
    try repeat(ctx, root, &row);
    try std.testing.expect(row.local_cleanup_verified);
    try std.testing.expectEqual(reports.Status.fail, row.status);
    try std.testing.expect(std.mem.startsWith(u8, row.detail, "repeat 1:"));
    try std.testing.expect(std.mem.indexOf(u8, row.processes_before, "child 42 42 101 S") != null);
    try std.testing.expect(std.mem.indexOf(u8, row.processes_at_assertion, "child 42 42 101 S") != null);
}

test "a report that cannot be written fails with the disk's reason, not a connection's" {
    const io = @import("failing_io.zig").write(error.NoSpaceLeft);
    // Within the writer's buffer, and past it.
    inline for (.{ "x", "x" ** 8192 }) |detail| {
        const report: reports.Report = .{ .host = "pi", .cases = &.{.{ .id = "close", .status = .pass, .detail = detail }} };
        for ([_]bool{ false, true }) |json| try std.testing.expectError(error.NoSpaceLeft, print(io, report, json));
    }
}

test "a control command that cannot be built for want of memory says so" {
    const io = std.testing.io;
    const ctx: Context = .{
        .gpa = std.testing.failing_allocator,
        .arena = std.testing.failing_allocator,
        .io = io,
        .host = "example-pi",
        .token = "0" ** 32,
        .exe = "",
        .end_ns = std.math.maxInt(i128),
    };
    try std.testing.expectError(error.OutOfMemory, ctx.control(.init, "", &.{}));
}
