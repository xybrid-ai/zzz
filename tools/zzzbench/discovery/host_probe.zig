//! This Mac's probe: started when nothing answers on its port, and, when it
//! still cannot be reached, the reason named in the operator's terms — what
//! holds the port and how to free it, or why the probe that was started
//! stopped.
//!
//! The port's holders come from `lsof`, their details from `ps`, both run
//! only on the way to an error. Without `lsof` the reason is less precise,
//! never wrong.

const std = @import("std");

const wire = @import("../wire.zig");
const process = @import("../process.zig");
const stand_in = @import("../stand_in.zig");
const tty = @import("../tty.zig");

/// How long a probe this started gets to answer. On a loaded machine half a
/// second is not enough for it to start.
const startup_ms: u32 = 3000;

/// One process, as `lsof` names it. The name is the arena's `lsof`'s output was
/// read into.
const Process = struct {
    pid: i32,
    /// The short command name: `zzzprobe`, `zzzbench`.
    command: []const u8,
};

const max_clients = 4;

/// Who has the port: the process listening on it, and the other processes
/// connected to it.
const Holders = struct {
    listener: ?Process = null,
    clients: [max_clients]Process = undefined,
    client_count: usize = 0,

    /// Borrows `self`.
    fn clientList(self: *const Holders) []const Process {
        return self.clients[0..self.client_count];
    }
};

/// Why the probe cannot be reached.
const Problem = union(enum) {
    /// A zzzprobe holds the port and serves another dashboard: a Mac probe
    /// serves one at a time.
    busy: struct { probe: Process, client: Process },
    /// A zzzprobe holds the port, serves nobody, and sends no Hello.
    silent: Process,
    /// Another program holds the port.
    taken: Process,
    /// The probe this started exited.
    exited,
    /// The probe this started is running, and has not answered yet.
    slow,
    /// None of the above can be told, without `lsof`.
    unknown,

    fn err(self: Problem) Error {
        return switch (self) {
            .busy => error.HostProbeBusy,
            .silent => error.HostProbeNotAnswering,
            .taken => error.HostProbePortTaken,
            .exited => error.HostProbeExited,
            .slow => error.HostProbeSlow,
            .unknown => error.HostProbeBootstrapFailed,
        };
    }
};

/// What `prepare` returns for each `Problem`.
const Error = error{
    HostProbeBusy,
    HostProbeNotAnswering,
    HostProbePortTaken,
    HostProbeExited,
    HostProbeSlow,
    HostProbeBootstrapFailed,
};

/// The reason in one line, for the dashboard's `c` picker: `report` prints
/// to stderr, which the dashboard has already drawn over. Static.
pub fn flash(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.HostProbeBusy => "this Mac's probe is serving another dashboard — quit that one and retry",
        error.HostProbeNotAnswering => "a zzzprobe holds this Mac's probe port and does not answer — stop it and retry",
        error.HostProbePortTaken => "another program holds this Mac's probe port — free it and retry",
        error.HostProbeExited => "this Mac's probe exited as it started — its output is in host-probe.log",
        error.HostProbeSlow => "this Mac's probe is still starting — retry in a moment",
        error.HostProbeBootstrapFailed => "this Mac's probe could not be reached or started",
        else => null,
    };
}

/// What failed, and what the probe that was started said. `last_line` is the
/// arena's of `start`, `log_path` the caller's own.
const Failure = struct {
    problem: Problem,
    started_pid: i32,
    /// Its last line of output, when it wrote one.
    last_line: []const u8 = "",
    /// Where that output went; null when it ran without a log.
    log_path: ?[]const u8 = null,
};

/// A probe answering on `endpoint`: the one there, or one started from
/// `ZZZBENCH_PROBE_BIN`, else the `zzzprobe` beside this executable. On
/// failure the reason is printed and returned as the error.
pub fn prepare(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, endpoint: []const u8) !void {
    if (wire.probeHealthy(endpoint)) return;
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_len = try std.process.executablePath(io, &exe_buf);
    const exe_dir = std.fs.path.dirname(exe_buf[0..exe_len]) orelse ".";
    const probe_path = if (std.c.getenv("ZZZBENCH_PROBE_BIN")) |path|
        std.mem.span(path)
    else
        try std.fs.path.join(arena, &.{ exe_dir, "zzzprobe" });
    std.Io.Dir.cwd().access(io, probe_path, .{ .execute = true }) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        tty.diag("zzzbench: supply a host probe beside zzzbench or set ZZZBENCH_PROBE_BIN ({f})\n", .{tty.safe(probe_path)});
        return error.HostProbeMissing;
    };
    const failure = try start(gpa, arena, io, endpoint, probe_path, try defaultLogPath(arena), startup_ms) orelse return;
    report(gpa, arena, io, endpoint, failure);
    return failure.problem.err();
}

/// Start the probe and wait for it; null once it answers.
fn start(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    endpoint: []const u8,
    probe_path: []const u8,
    log_path: ?[]const u8,
    wait_ms: u32,
) !?Failure {
    const log = try openLog(io, log_path);
    // Only a log this probe writes is its output. When that log cannot be
    // created, one an earlier probe left at the path would put that probe's
    // last words in this one's mouth.
    const written: ?[]const u8 = if (log != null) log_path else null;
    // Spawn directly rather than through `sh ... &`: the run helper can
    // reap the shell's process tree after returning. No inherited terminal
    // descriptors and a fresh process group make this daemon independent of
    // the bench TUI. Its output goes to the log, so a probe that stops can
    // say why.
    var child = process.spawn(io, .{
        .argv = &.{ probe_path, endpoint, "--allow-exec" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = if (log) |file| .{ .file = file } else .ignore,
        .pgid = 0,
    }) catch |err| {
        if (log) |file| file.close(io);
        return err;
    };
    if (log) |file| file.close(io);
    const started_pid: i32 = @intCast(child.id.?);

    const deadline_ns = process.now() + @as(i128, wait_ms) * std.time.ns_per_ms;
    var exited = false;
    while (process.now() < deadline_ns) {
        try std.Io.sleep(io, .fromMilliseconds(25), .awake);
        // An exit is the reason; there is no point waiting for an answer.
        if (process.poll(&child) catch null) |_| {
            exited = true;
            break;
        }
        if (wire.probeHealthy(endpoint)) return null;
    }
    const holders = try portHolders(gpa, arena, io, endpoint, .{});
    return .{
        .problem = classify(holders, started_pid, exited),
        .started_pid = started_pid,
        .last_line = if (written) |path| try lastLogLine(arena, io, path) else "",
        .log_path = written,
    };
}

/// The reason, from who holds the port (null without `lsof`) and whether
/// the probe this started has exited.
fn classify(holders: ?Holders, started_pid: i32, exited: bool) Problem {
    const known = holders orelse return if (exited) .exited else .unknown;
    if (known.listener) |listener| {
        if (listener.pid != started_pid) {
            if (!std.mem.eql(u8, listener.command, "zzzprobe")) return .{ .taken = listener };
            for (known.clientList()) |client| {
                if (client.pid != listener.pid) return .{ .busy = .{ .probe = listener, .client = client } };
            }
            return .{ .silent = listener };
        }
    }
    return if (exited) .exited else .slow;
}

/// `lsof`'s field output (`-FpcnT`) for `port`: the listener, and the
/// processes whose connections end at the port on loopback, where a probe
/// listens. `self_pid`'s own connections are not clients, and neither is a
/// connection to the same port on another machine: an iPhone's probe is on
/// 7779 too.
fn parseLsof(arena: std.mem.Allocator, output: []const u8, port: u16, self_pid: i32) !Holders {
    var holders: Holders = .{};
    var pid: i32 = 0;
    var command: []const u8 = "";
    var name: []const u8 = "";
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len < 1) continue;
        const value = line[1..];
        switch (line[0]) {
            'p' => {
                pid = std.fmt.parseInt(i32, value, 10) catch 0;
                command = "";
            },
            'c' => command = try arena.dupe(u8, value),
            'f' => name = "",
            'n' => name = value,
            'T' => {
                if (!std.mem.startsWith(u8, value, "ST=")) continue;
                const state = value["ST=".len..];
                const found: Process = .{ .pid = pid, .command = command };
                if (std.mem.eql(u8, state, "LISTEN") and endsWithPort(name, port)) {
                    holders.listener = found;
                } else if (std.mem.eql(u8, state, "ESTABLISHED") and pid != self_pid) {
                    const arrow = std.mem.indexOf(u8, name, "->") orelse continue;
                    const far = name[arrow + 2 ..];
                    if (!isLoopback(far) or !endsWithPort(far, port)) continue;
                    if (holders.client_count == max_clients or contains(holders.clientList(), pid)) continue;
                    holders.clients[holders.client_count] = found;
                    holders.client_count += 1;
                }
            },
            else => {},
        }
    }
    return holders;
}

/// `127.0.0.1:7779` or `[::1]:7779`, as `lsof -n` writes them.
fn isLoopback(address: []const u8) bool {
    return std.mem.startsWith(u8, address, "127.") or std.mem.startsWith(u8, address, "[::1]:");
}

fn endsWithPort(address: []const u8, port: u16) bool {
    const colon = std.mem.lastIndexOfScalar(u8, address, ':') orelse return false;
    const parsed = std.fmt.parseInt(u16, address[colon + 1 ..], 10) catch return false;
    return parsed == port;
}

fn contains(processes: []const Process, pid: i32) bool {
    for (processes) |known| {
        if (known.pid == pid) return true;
    }
    return false;
}

/// Who holds a `tcp:` endpoint's port; null when that cannot be told.
fn portHolders(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, endpoint: []const u8, query: process.Query) error{ OutOfMemory, Canceled }!?Holders {
    if (!std.mem.startsWith(u8, endpoint, "tcp:")) return null;
    const port = (wire.parseTcpEndpoint(endpoint) catch return null).port;
    var spec_buf: [16]u8 = undefined;
    const spec = std.fmt.bufPrint(&spec_buf, "-iTCP:{d}", .{port}) catch return null;
    const argv = [_][]const u8{ "lsof", "-nP", spec, "-FpcnT" };
    const result = process.capture(gpa, io, &argv, query.timeout_ms, query.environ_map) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        error.Timeout => {
            if (query.on_timeout) |tell| tell(&argv, query.timeout_ms);
            return null;
        },
        else => return null,
    };
    defer result.deinit(gpa);
    // 1 is "nothing matched".
    if (result.term != .exited or result.term.exited > 1) return null;
    return try parseLsof(arena, result.stdout, port, std.c.getpid());
}

/// When a process started and its command line, from `ps`.
const Detail = struct {
    started: []const u8,
    args: []const u8,
};

/// One `ps -o lstart=,args=` line, in the C locale `describe` runs it in: a
/// fixed 24-column start time, then the command line. Borrows `line`.
fn parsePs(line: []const u8) ?Detail {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len <= 24) return null;
    return .{
        .started = std.mem.trim(u8, trimmed[0..24], " "),
        .args = std.mem.trim(u8, trimmed[24..], " "),
    };
}

/// `pid`'s start time and command line; null when `ps` does not give them.
fn describe(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    pid: i32,
    query: process.Query,
) error{ OutOfMemory, Canceled }!?Detail {
    var pid_buf: [16]u8 = undefined;
    const pid_text = std.fmt.bufPrint(&pid_buf, "{d}", .{pid}) catch return null;
    // `lstart` follows the locale, and in French (`mar.  6 oct. 12:00:00
    // 2026`) runs past the 24 columns `parsePs` splits at. Only the time is
    // pinned, so the command line keeps the operator's character set.
    const argv = [_][]const u8{ "env", "-u", "LC_ALL", "LC_TIME=C", "ps", "-o", "lstart=,args=", "-p", pid_text };
    const result = process.capture(gpa, io, &argv, query.timeout_ms, query.environ_map) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        error.Timeout => {
            if (query.on_timeout) |tell| tell(&argv, query.timeout_ms);
            return null;
        },
        else => return null,
    };
    defer result.deinit(gpa);
    if (result.term != .exited or result.term.exited != 0) return null;
    const detail = parsePs(result.stdout) orelse return null;
    return .{
        .started = try arena.dupe(u8, detail.started),
        .args = try arena.dupe(u8, detail.args),
    };
}

/// The log's last non-empty line, a part of `text`, or "".
fn lastLine(text: []const u8) []const u8 {
    var lines = std.mem.splitBackwardsScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return "";
}

fn lastLogLine(arena: std.mem.Allocator, io: std.Io, path: []const u8) error{ OutOfMemory, Canceled }![]const u8 {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024)) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return "",
    };
    return lastLine(text);
}

/// The probe's log, created anew for each probe started; null runs the
/// probe without one.
fn openLog(io: std.Io, log_path: ?[]const u8) error{Canceled}!?std.Io.File {
    const path = log_path orelse return null;
    if (std.fs.path.dirname(path)) |dir| std.Io.Dir.cwd().createDirPath(io, dir) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    return std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => null,
    };
}

/// `$XDG_CACHE_HOME/zzzbench/host-probe.log`, else under `~/.cache`; null with
/// neither. The path is `arena`'s.
fn defaultLogPath(arena: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    if (std.c.getenv("XDG_CACHE_HOME")) |cache| {
        return try std.fs.path.join(arena, &.{ std.mem.span(cache), "zzzbench", "host-probe.log" });
    }
    const home = std.c.getenv("HOME") orelse return null;
    return try std.fs.path.join(arena, &.{ std.mem.span(home), ".cache", "zzzbench", "host-probe.log" });
}

fn report(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    endpoint: []const u8,
    failure: Failure,
) void {
    switch (failure.problem) {
        .busy => |busy| {
            tty.diag("zzzbench: this Mac's probe port ({f}) is serving another dashboard:\n", .{tty.safe(endpoint)});
            printProcess(gpa, arena, io, "probe", busy.probe);
            printProcess(gpa, arena, io, "serving", busy.client);
            tty.diag(
                "  A Mac probe serves one dashboard at a time: quit that one (or `kill {d}`) and run this again.\n" ++
                    "  `kill {d}` too, and this build starts its own probe.\n",
                .{ busy.client.pid, busy.probe.pid },
            );
        },
        .silent => |probe| {
            tty.diag("zzzbench: this Mac's probe port ({f}) is held by a zzzprobe that does not answer:\n", .{tty.safe(endpoint)});
            printProcess(gpa, arena, io, "probe", probe);
            tty.diag("  Stop it (`kill {d}`) and run this again.\n", .{probe.pid});
        },
        .taken => |holder| {
            tty.diag("zzzbench: this Mac's probe port ({f}) is in use by another program:\n", .{tty.safe(endpoint)});
            printProcess(gpa, arena, io, "holder", holder);
            tty.diag("  Free the port and run this again.\n", .{});
        },
        .exited => tty.diag("zzzbench: this Mac's probe exited as it started: {f}\n", .{
            tty.quoted(if (failure.last_line.len > 0) failure.last_line else "(it wrote nothing)", 256),
        }),
        .slow => tty.diag(
            "zzzbench: this Mac's probe (pid {d}) did not answer within {d} s; it may still be starting. Run this again in a moment.\n",
            .{ failure.started_pid, startup_ms / 1000 },
        ),
        .unknown => {
            tty.diag("zzzbench: nothing answers on this Mac's probe port ({f}), and the probe started there did not either.\n", .{tty.safe(endpoint)});
            if (std.mem.startsWith(u8, endpoint, "tcp:")) {
                if (wire.parseTcpEndpoint(endpoint)) |tcp| {
                    tty.diag("  `lsof -nP -iTCP:{d}` shows what holds the port.\n", .{tcp.port});
                } else |_| {}
            }
        },
    }
    if (failure.problem == .exited or failure.problem == .slow or failure.problem == .unknown) {
        if (failure.log_path) |path| tty.diag("  Its output: {f}\n", .{tty.safe(path)});
    }
}

/// `  label    pid N, since <start>: <command line>`.
fn printProcess(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, label: []const u8, shown: Process) void {
    // The reason is already known, and worth more than what this adds to it:
    // no failure here may take its place.
    if (describe(gpa, arena, io, shown.pid, .{}) catch null) |detail| {
        tty.diag("  {s: <8} pid {d}, since {f}: {f}\n", .{ label, shown.pid, tty.safe(detail.started), tty.quoted(detail.args, 256) });
    } else {
        tty.diag("  {s: <8} pid {d}: {f}\n", .{ label, shown.pid, tty.safe(shown.command) });
    }
}

const sample_lsof =
    \\p10001
    \\czzzbench
    \\f3
    \\n127.0.0.1:60000->127.0.0.1:7779
    \\TST=ESTABLISHED
    \\TQR=4224
    \\TQS=0
    \\p10002
    \\czzzprobe
    \\f3
    \\n127.0.0.1:7779
    \\TST=LISTEN
    \\TQR=0
    \\TQS=0
    \\f4
    \\n127.0.0.1:7779->127.0.0.1:60000
    \\TST=ESTABLISHED
    \\TQR=0
    \\TQS=0
    \\
;

test "lsof shows the probe on the port and the dashboard it serves" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Simulate a second dashboard holding the probe.
    const holders = try parseLsof(arena, sample_lsof, 7779, 1);
    try std.testing.expectEqual(@as(i32, 10002), holders.listener.?.pid);
    try std.testing.expectEqualStrings("zzzprobe", holders.listener.?.command);
    // The probe's own end of the connection is not a client.
    try std.testing.expectEqual(@as(usize, 1), holders.client_count);
    try std.testing.expectEqual(@as(i32, 10001), holders.clients[0].pid);
    try std.testing.expectEqualStrings("zzzbench", holders.clients[0].command);
    // This process's own connections are not clients either.
    const as_self = try parseLsof(arena, sample_lsof, 7779, 10001);
    try std.testing.expectEqual(@as(usize, 0), as_self.client_count);
    // Nor is a dashboard comparing an iPhone: the phone's probe is on 7779
    // too, but that connection ends on the phone, not on this Mac's loopback.
    const phone = "p30001\nczzzbench\nf7\nn192.0.2.9:52011->192.0.2.20:7779\nTST=ESTABLISHED\n";
    const with_phone = try parseLsof(arena, phone ++ sample_lsof, 7779, 1);
    try std.testing.expectEqual(@as(usize, 1), with_phone.client_count);
    try std.testing.expectEqual(@as(i32, 10001), with_phone.clients[0].pid);
    const v6_client = try parseLsof(arena, "p77\nczzzbench\nf3\nn[::1]:61000->[::1]:7779\nTST=ESTABLISHED\n", 7779, 1);
    try std.testing.expectEqual(@as(usize, 1), v6_client.client_count);
    // Another port is someone else's business.
    const other = try parseLsof(arena, sample_lsof, 7791, 1);
    try std.testing.expect(other.listener == null and other.client_count == 0);
    // IPv6 and wildcard listeners.
    const v6 = try parseLsof(arena, "p9\ncpython3\nf5\nn[::1]:7779\nTST=LISTEN\n", 7779, 1);
    try std.testing.expectEqualStrings("python3", v6.listener.?.command);
    const wildcard = try parseLsof(arena, "p9\ncpython3\nf5\nn*:7779\nTST=LISTEN\n", 7779, 1);
    try std.testing.expectEqualStrings("python3", wildcard.listener.?.command);
}

test "the reason follows from who holds the port and how the started probe fared" {
    var holders: Holders = .{ .listener = .{ .pid = 10002, .command = "zzzprobe" } };
    // A probe nobody else is using, that does not answer.
    try std.testing.expectEqual(Problem{ .silent = holders.listener.? }, classify(holders, 500, true));
    holders.clients[0] = .{ .pid = 10001, .command = "zzzbench" };
    holders.client_count = 1;
    const busy = classify(holders, 500, true);
    try std.testing.expectEqual(@as(i32, 10001), busy.busy.client.pid);
    try std.testing.expectEqual(error.HostProbeBusy, busy.err());
    // Not a probe at all.
    const taken = classify(.{ .listener = .{ .pid = 9, .command = "python3" } }, 500, true);
    try std.testing.expectEqualStrings("python3", taken.taken.command);
    // The started probe is the listener: still starting.
    try std.testing.expectEqual(Problem.slow, classify(.{ .listener = .{ .pid = 500, .command = "zzzprobe" } }, 500, false));
    // Nothing on the port.
    try std.testing.expectEqual(Problem.exited, classify(.{}, 500, true));
    try std.testing.expectEqual(Problem.slow, classify(.{}, 500, false));
    // Without lsof, an exit is still an exit.
    try std.testing.expectEqual(Problem.exited, classify(null, 500, true));
    try std.testing.expectEqual(Problem.unknown, classify(null, 500, false));
}

test "ps lines and log tails" {
    const detail = parsePs("Mon Jan  1 12:00:00 2024     /Users/example/zzz/zig-out/bin/zzzprobe tcp:7779 --allow-exec\n").?;
    try std.testing.expectEqualStrings("Mon Jan  1 12:00:00 2024", detail.started);
    try std.testing.expectEqualStrings("/Users/example/zzz/zig-out/bin/zzzprobe tcp:7779 --allow-exec", detail.args);
    try std.testing.expectEqual(@as(?Detail, null), parsePs("short\n"));
    try std.testing.expectEqualStrings("zzzprobe: bind failed: AddressInUse", lastLine("zzzprobe: starting\nzzzprobe: bind failed: AddressInUse\n\n"));
    try std.testing.expectEqualStrings("", lastLine(""));
}

test "a start time reads the same in any locale" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    if (std.c.getenv("PATH")) |path| try environ.put("PATH", std.mem.span(path));
    // French writes `mar.  6 oct. 12:00:00 2026`, which a 24-column split
    // cuts before its year. Where French is not installed, ps falls back
    // to the C locale and this passes either way.
    try environ.put("LC_ALL", "fr_FR.UTF-8");
    const detail = try describe(std.testing.allocator, arena_state.allocator(), std.testing.io, std.c.getpid(), .{ .environ_map = &environ }) orelse
        return error.SkipZigTest;
    // `Tue Oct  6 12:00:00 2026`
    try std.testing.expectEqual(@as(usize, 24), detail.started.len);
    for ([_]usize{ 3, 7, 10, 19 }) |column| try std.testing.expectEqual(@as(u8, ' '), detail.started[column]);
    try std.testing.expectEqual(@as(u8, ':'), detail.started[13]);
    try std.testing.expectEqual(@as(u8, ':'), detail.started[16]);
}

test "every reason has a line for the dashboard" {
    inline for (@typeInfo(Error).error_set.?) |reason| {
        try std.testing.expect(flash(@field(Error, reason.name)) != null);
    }
    try std.testing.expectEqual(@as(?[]const u8, null), flash(error.SelectionCancelled));
}

/// A free loopback port, released for the test to use.
fn freePort() !u16 {
    const net = @import("net_compat");
    const fd = try net.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer net.close(fd);
    const any: net.Address = .initIp4(.{ 127, 0, 0, 1 }, 0);
    try net.bind(fd, any.ptr(), any.len());
    var addr: std.posix.sockaddr.in = undefined;
    var len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.in);
    if (std.c.getsockname(fd, @ptrCast(&addr), &len) != 0) return error.GetSockNameFailed;
    return std.mem.bigToNative(u16, addr.port);
}

fn fakeProbe(tmp: *std.testing.TmpDir, script: []const u8) ![:0]const u8 {
    const io = std.testing.io;
    const file = try tmp.dir.createFile(io, "zzzprobe", .{ .permissions = .fromMode(0o755) });
    try file.writeStreamingAll(io, script);
    file.close(io);
    return tmp.dir.realPathFileAlloc(io, "zzzprobe", std.testing.allocator);
}

test "a probe that exits as it starts is reported with its last words" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const probe = try fakeProbe(&tmp, "#!/bin/sh\necho 'zzzprobe: starting' >&2\necho 'zzzprobe: --engine not accessible' >&2\nexit 1\n");
    defer std.testing.allocator.free(probe);
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const log = try std.fs.path.join(arena, &.{ root, "logs", "host-probe.log" });
    const endpoint = try std.fmt.allocPrint(arena, "tcp:{d}", .{try freePort()});
    const failure = (try start(std.testing.allocator, arena, std.testing.io, endpoint, probe, log, 2000)).?;
    try std.testing.expectEqual(Problem.exited, failure.problem);
    try std.testing.expectEqualStrings("zzzprobe: --engine not accessible", failure.last_line);
    try std.testing.expectEqualStrings(log, failure.log_path.?);
}

test "a log that could not be started afresh is not quoted" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // An earlier probe's log this one cannot truncate: read-only, as a log
    // left by a `sudo` run is to everyone else.
    const old = try tmp.dir.createFile(io, "host-probe.log", .{ .permissions = .fromMode(0o444) });
    try old.writeStreamingAll(io, "zzzprobe: an earlier probe's last words\n");
    old.close(io);
    const log = try tmp.dir.realPathFileAlloc(io, "host-probe.log", std.testing.allocator);
    defer std.testing.allocator.free(log);
    const probe = try fakeProbe(&tmp, "#!/bin/sh\nexit 1\n");
    defer std.testing.allocator.free(probe);
    const endpoint = try std.fmt.allocPrint(arena, "tcp:{d}", .{try freePort()});
    const failure = (try start(std.testing.allocator, arena, io, endpoint, probe, log, 2000)).?;
    try std.testing.expectEqual(Problem.exited, failure.problem);
    // Root can truncate it anyway, and then it is this probe's, and empty.
    try std.testing.expectEqualStrings("", failure.last_line);
}

test "a probe that never answers is slow, not dead" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Starts, and then neither listens nor exits within the wait.
    const probe = try fakeProbe(&tmp, "#!/bin/sh\nexec sleep 5\n");
    defer std.testing.allocator.free(probe);
    const endpoint = try std.fmt.allocPrint(arena, "tcp:{d}", .{try freePort()});
    const failure = (try start(std.testing.allocator, arena, std.testing.io, endpoint, probe, null, 300)).?;
    defer {
        _ = std.c.kill(failure.started_pid, std.posix.SIG.KILL);
        var status: c_int = 0;
        _ = std.c.waitpid(failure.started_pid, &status, 0);
    }
    // Without lsof nothing says the port is free, so it cannot say more.
    try std.testing.expect(failure.problem == .slow or failure.problem == .unknown);
}

test "a probe started here does not keep another device's connection open" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const net = @import("net_compat");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Relative, so that it fits a socket address wherever the checkout is.
    const device_endpoint = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/device.sock", .{tmp.sub_path});
    const address: net.Address = try .initUnix(device_endpoint);
    const listener = try net.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer net.close(listener);
    try net.bind(listener, address.ptr(), address.len());
    try net.listen(listener, 1);
    const bench = try wire.connectEndpoint(device_endpoint);
    var bench_open = true;
    defer if (bench_open) net.close(bench);
    const device = try net.accept(listener, null, null, 0);
    defer net.close(device);

    // Outlives the bench's descriptor, and the wait below.
    const probe = try fakeProbe(&tmp, "#!/bin/sh\nexec sleep 60\n");
    defer std.testing.allocator.free(probe);
    const endpoint = try std.fmt.allocPrint(arena, "tcp:{d}", .{try freePort()});
    const failure = (try start(std.testing.allocator, arena, std.testing.io, endpoint, probe, null, 1)).?;
    defer {
        _ = std.c.kill(failure.started_pid, std.posix.SIG.KILL);
        var status: c_int = 0;
        _ = std.c.waitpid(failure.started_pid, &status, 0);
    }

    net.close(bench);
    bench_open = false;
    var pending = [_]std.posix.pollfd{.{ .fd = device, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(1, try std.posix.poll(&pending, 5000));
    var bytes: [1]u8 = undefined;
    try std.testing.expectEqual(0, try std.posix.read(device, &bytes));
    // The probe was running all along.
    var status: c_int = 0;
    try std.testing.expectEqual(0, std.c.waitpid(failure.started_pid, &status, std.c.W.NOHANG));
}

test "a port another program holds is named, with that program" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const net = @import("net_compat");
    // This test process listens on the port and never sends a Hello.
    const listener = try net.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer net.close(listener);
    const any: net.Address = .initIp4(.{ 127, 0, 0, 1 }, 0);
    try net.bind(listener, any.ptr(), any.len());
    try net.listen(listener, 4);
    var addr: std.posix.sockaddr.in = undefined;
    var len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.in);
    try std.testing.expectEqual(@as(c_int, 0), std.c.getsockname(listener, @ptrCast(&addr), &len));
    const endpoint = try std.fmt.allocPrint(arena, "tcp:{d}", .{std.mem.bigToNative(u16, addr.port)});
    const holders = try portHolders(std.testing.allocator, arena, std.testing.io, endpoint, .{}) orelse return error.SkipZigTest;
    try std.testing.expectEqual(@as(i32, std.c.getpid()), holders.listener.?.pid);
    const problem = classify(holders, -1, true);
    try std.testing.expect(problem == .taken);
}

fn readSampleLsof(arena: std.mem.Allocator) !void {
    const holders = try parseLsof(arena, sample_lsof, 7779, 1);
    try std.testing.expectEqualStrings("zzzprobe", holders.listener.?.command);
    try std.testing.expectEqualStrings("zzzbench", holders.clients[0].command);
}

fn describeExample(arena: std.mem.Allocator) !void {
    const failing_io = @import("../failing_io.zig");
    const io = failing_io.spawnAfter(&.{"echo 'Mon Jan  1 12:00:00 2024 /opt/example/zzzprobe tcp:7779'"}, error.AccessDenied);
    const detail = (try describe(std.testing.allocator, arena, io, 1, .{})).?;
    try std.testing.expectEqualStrings("Mon Jan  1 12:00:00 2024", detail.started);
    try std.testing.expectEqualStrings("/opt/example/zzzprobe tcp:7779", detail.args);
}

test "a reason that cannot be found for want of memory is not guessed at" {
    const failing_allocator = @import("../failing_allocator.zig");
    try failing_allocator.checkEachInArena(readSampleLsof, .{});
    try failing_allocator.checkEachInArena(describeExample, .{});
    const failing_io = @import("../failing_io.zig");
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    inline for (.{ error.OutOfMemory, error.Canceled }) |failure| {
        const io = failing_io.spawn(failure);
        try std.testing.expectError(failure, portHolders(gpa, arena, io, "tcp:7779", .{}));
        try std.testing.expectError(failure, describe(gpa, arena, io, 1, .{}));
    }
    // Without `lsof` nothing is known, and that is not a failure.
    try std.testing.expectEqual(@as(?Holders, null), try portHolders(gpa, arena, failing_io.spawn(error.AccessDenied), "tcp:7779", .{}));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "host-probe.log", .data = "zzzprobe: bind failed\n" });
    const log = try tmp.dir.realPathFileAlloc(std.testing.io, "host-probe.log", gpa);
    defer gpa.free(log);
    var none = std.heap.FixedBufferAllocator.init(&.{});
    try std.testing.expectError(error.OutOfMemory, lastLogLine(none.allocator(), std.testing.io, log));
    try std.testing.expectEqualStrings("zzzprobe: bind failed", try lastLogLine(arena, std.testing.io, log));
    try std.testing.expectEqualStrings("", try lastLogLine(arena, std.testing.io, "/nonexistent-zzzbench/host-probe.log"));
}

test "a cancelled start is neither a missing probe nor one without a log" {
    const failing_io = @import("../failing_io.zig");
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const endpoint = try std.fmt.allocPrint(arena, "tcp:{d}", .{try freePort()});
    try std.testing.expectError(error.Canceled, prepare(gpa, arena, failing_io.access(error.Canceled), endpoint));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const log = try std.fs.path.join(arena, &.{ root, "logs", "host-probe.log" });
    try std.testing.expectError(error.Canceled, openLog(failing_io.createFile(error.Canceled), log));
    // A log that cannot be made is one the probe runs without.
    try std.testing.expectEqual(@as(?std.Io.File, null), try openLog(failing_io.createFile(error.AccessDenied), log));
}

test "a probe that cannot be run is one that exited, and is reaped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const probe = try fakeProbe(&tmp, "#!/no-such-zzzbench-interpreter\n");
    defer std.testing.allocator.free(probe);
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    const log = try std.fs.path.join(arena, &.{ root, "host-probe.log" });
    const endpoint = try std.fmt.allocPrint(arena, "tcp:{d}", .{try freePort()});
    const failure = (try start(std.testing.allocator, arena, std.testing.io, endpoint, probe, log, 2000)).?;
    try std.testing.expectEqual(Problem.exited, failure.problem);
    // Whoever tried to run it says which file it was.
    try std.testing.expect(std.mem.indexOf(u8, failure.last_line, probe) != null);
    try stand_in.expectReaped(failure.started_pid);
}

test "a wedged lsof or ps leaves the reason unknown, is ended, and is named" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lsof: stand_in.StandIn = try .init("lsof", "echo p4830; exec sleep 30");
    defer lsof.deinit();
    const started = process.now();
    try std.testing.expectEqual(@as(?Holders, null), try portHolders(gpa, arena, io, "tcp:7779", .{ .timeout_ms = 100, .environ_map = &lsof.environ, .on_timeout = stand_in.TimeoutReport.keep }));
    try std.testing.expectEqualStrings("zzzbench: `lsof -nP -iTCP:7779 -FpcnT` did not answer within 0 s\n", stand_in.TimeoutReport.take());
    try lsof.expectNothingLeft();
    var ps: stand_in.StandIn = try .init("ps", "exec sleep 30");
    defer ps.deinit();
    try std.testing.expectEqual(@as(?Detail, null), try describe(gpa, arena, io, 4830, .{ .timeout_ms = 100, .environ_map = &ps.environ, .on_timeout = stand_in.TimeoutReport.keep }));
    try std.testing.expectEqualStrings("zzzbench: `env -u LC_ALL LC_TIME=C ps -o lstart=,args= -p 4830` did not answer within 0 s\n", stand_in.TimeoutReport.take());
    try ps.expectNothingLeft();
    try std.testing.expect(process.now() - started < 2 * std.time.ns_per_s);
}
