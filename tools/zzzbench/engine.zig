//! What the bench knows about an inference engine: the headline
//! numbers it reports, and (for the host-local dev loop) how to spawn
//! one.

const std = @import("std");
const contract = @import("engine_contract");
const proto = @import("proto");
const bundle = @import("bundle.zig");
const process = @import("process.zig");
const StandIn = @import("stand_in.zig").StandIn;

pub const Engine = struct {
    name: []const u8,
    tok_s: f32,
    /// Model label rendered in the title bar. Optional — empty means
    /// "no engine attached, just device telemetry".
    model: []const u8 = "",
    progress: Progress = .{},
};

/// `EngineReport.phase` values, named so the wire's magic numbers do
/// not have to be re-derived at every comparison.
pub const phase_prefill: u8 = 0;
pub const phase_decode: u8 = 1;
pub const phase_done: u8 = 2;

/// What the dashboard is looking at. These were two states — running
/// and not — until the header began reporting them differently. A
/// finished run is a result worth reading; an empty session and a
/// crashed one are not, and they are not each other either.
pub const State = enum { never_ran, running, complete, failed };

pub const Progress = struct {
    have_report: bool = false,
    /// A successful run request is live before the first report arrives.
    /// Model loading can take seconds on a phone; that is not an idle run.
    requested: bool = false,
    /// 255 until the first report; no phase the engine can send.
    phase: u8 = 255,
    token_index: u32 = 0,
    tokens_total: u32 = 0,
    /// Both rates are 0 until a report carries a usable one (`validTokS`).
    decode_tok_s: f32 = 0,
    prefill_tok_s: f32 = 0,
    /// Nanoseconds of decode elapsed: running total during the run,
    /// and the run's total wall time on the final report. This is the
    /// denominator behind `decode_tok_s`, so the two together are
    /// self-checking — tokens ÷ seconds must give the headline rate.
    elapsed_ns: u64 = 0,
    /// Set when the bench watched its own engine die without a final
    /// report, or lost the connection a probe-side run was reporting
    /// over. The probe-side crash needs no flag — see `state`.
    failed: bool = false,
    /// The operator gave up on this run, but the device may not have: a
    /// probe-spawned engine cannot be stopped from here, and a busy
    /// probe ignores the next request. Until that run's terminal report
    /// arrives, everything the device sends still belongs to it — so it
    /// is dropped rather than drawn as the run asked for since, under a
    /// model and a policy it never ran. Outlives `reset` for that reason.
    abandoned: bool = false,

    pub fn markStarted(self: *Progress, tokens_total: u32) void {
        // A probe ignores another request while busy. Preserve its current
        // progress in that case instead of making it appear to restart.
        if (self.isRunning()) return;
        self.* = .{ .requested = true, .tokens_total = tokens_total };
    }

    /// What the run is doing, for the screen. Static.
    pub fn activityLabel(self: Progress) []const u8 {
        if (!self.have_report) return "starting";
        return if (self.phase == phase_prefill) "prefill" else "decoding";
    }

    /// The run ended without producing a result: the host-local engine
    /// exited unclean, never started at all, or its probe went away.
    pub fn markFailed(self: *Progress) void {
        self.failed = true;
    }

    /// Written off by the operator while the device may still be at it.
    pub fn markAbandoned(self: *Progress) void {
        self.failed = true;
        self.abandoned = true;
    }

    /// The connection an abandoned run reported over is gone, and its
    /// terminal report with it. Holding the quarantine for a report that
    /// can no longer arrive would bench the device for the session.
    pub fn connectionLost(self: *Progress) void {
        self.abandoned = false;
    }

    /// A fresh run's state, keeping only the quarantine: that is a fact
    /// about the device, not about the result being cleared.
    pub fn reset(self: *Progress) void {
        const quarantined = self.abandoned;
        self.* = .{ .abandoned = quarantined };
    }

    /// `update`, unless the report belongs to an abandoned run. False
    /// when it was dropped. The terminal report is dropped too, but it
    /// is the device saying it is free, so it ends the quarantine.
    pub fn take(self: *Progress, rep: proto.EngineReport) bool {
        if (self.abandoned) {
            if (rep.phase == phase_done) self.abandoned = false;
            return false;
        }
        self.update(rep);
        return true;
    }

    /// A report is proof of life, so it outranks `failed`. A probe whose
    /// socket dropped mid-run is marked failed because nothing more may
    /// ever arrive; when it reconnects and the run turns out to have
    /// survived, the reports that follow are the run, and leaving the
    /// flag set would caption a finished benchmark `NO RESULT` with its
    /// rate sitting right beside it. A dead host-local engine cannot get
    /// here: its pipe is closed before the flag is set. Callers holding a
    /// live stream go through `take`, which knows about abandoned runs.
    pub fn update(self: *Progress, rep: proto.EngineReport) void {
        self.failed = false;
        self.have_report = true;
        self.phase = rep.phase;
        self.token_index = rep.token_index;
        self.tokens_total = rep.tokens_total;
        self.decode_tok_s = rateOrZero(rep.decode_tok_s);
        self.prefill_tok_s = rateOrZero(rep.prefill_tok_s);
        self.elapsed_ns = rep.ts_ns;
    }

    /// A final report is only a *result* if it carries a rate.
    ///
    /// When a probe's engine exits without sending phase 2 — a crash,
    /// a kill, a missing model — the probe synthesizes one so the
    /// bench's terminator fires, and that report is all zeroes. Taking
    /// phase alone would render it as a completed benchmark whose
    /// answer was 0.00 tok/s. A real engine's final report never has a
    /// non-positive rate: it divides tokens by elapsed with the token
    /// count floored at one.
    pub fn state(self: Progress) State {
        if (self.failed or self.abandoned) return .failed;
        if (!self.have_report) return if (self.requested) .running else .never_ran;
        if (self.phase <= phase_decode) return .running;
        // Zero tokens is not a result whatever rate came with it. An
        // engine that decoded nothing and reported a rate anyway is
        // reporting a division, not a measurement — that is exactly how
        // a 9999 tok/s headline reached the dashboard.
        if (self.producedTokens() == 0) return .failed;
        return if (validTokS(self.decode_tok_s)) .complete else .failed;
    }

    /// Includes loading before the first report, then prefill and decode.
    pub fn isRunning(self: Progress) bool {
        return self.state() == .running;
    }

    /// Seconds of decode behind the headline figure.
    pub fn elapsedSeconds(self: Progress) f64 {
        return @as(f64, @floatFromInt(self.elapsed_ns)) / std.time.ns_per_s;
    }

    /// Tokens actually produced. Distinct from `tokens_total`, which is
    /// the target: mid-run they differ by everything still to come,
    /// and even at the end they differ if the engine stopped on EOS.
    /// This is the numerator behind `decode_tok_s`, so it is the one
    /// to show beside the elapsed time.
    pub fn producedTokens(self: Progress) u32 {
        return self.token_index;
    }
};

/// The one rule for a throughput, wherever it comes from: finite and above
/// zero, and still both as an f32, which is what reports and the dashboard
/// hold. Engines report NaN before the first timing window closes, and 0 in
/// phases where the field has no meaning yet.
pub fn validTokS(rate: f64) bool {
    const held: f32 = @floatCast(rate);
    return std.math.isFinite(held) and held > 0;
}

/// A reported rate as it is kept: 0, "no rate", when it is not one.
pub fn rateOrZero(reported: f32) f32 {
    return if (validTokS(reported)) reported else 0;
}

/// A rate from text, in plain or scientific decimal. `parseFloat` alone
/// also reads `1_000`, `0x14`, `inf` and `nan`.
pub fn parseTokS(comptime T: type, text: []const u8) ?T {
    if (std.mem.indexOfNone(u8, text, "0123456789.eE+-") != null) return null;
    const rate = std.fmt.parseFloat(T, text) catch return null;
    return if (validTokS(rate)) rate else null;
}

/// What `parseSpec` takes, for the diagnostics that refuse a spec.
pub const spec_format = "NAME:RATE, a name and its tok/s above zero, e.g. zzz:20.5";

/// `NAME:RATE`, the `--engine` / `--compare` spec. The name borrows from
/// `spec`.
pub fn parseSpec(spec: []const u8) ?Engine {
    const colon = std.mem.indexOfScalar(u8, spec, ':') orelse return null;
    const name = std.mem.trim(u8, spec[0..colon], " \t");
    if (name.len == 0) return null;
    const tok_s = parseTokS(f32, spec[colon + 1 ..]) orelse return null;
    return .{ .name = name, .tok_s = tok_s };
}

/// Wraps a spawned engine subprocess (e.g. zzz). Used for
/// the bench-local mac-host case only — the dev loop where bench,
/// synthetic probe, and engine all run on the same host. On-device
/// engine spawn is the probe's job; see the `r` keypress handler for
/// the broadcast path.
pub const Runner = struct {
    allocator: std.mem.Allocator,
    /// Io used to spawn/kill the engine child (0.16 routes process
    /// control through the Io interface).
    io: std.Io,
    child: ?std.process.Child = null,
    // The run owns its pipes even after waitpid reaps the child. Buffered
    // stdout can still contain the final report (or a broken frame).
    term: ?std.process.Child.Term = null,
    terminal: ?proto.EngineReport = null,
    deadline_ns: i128 = 0,
    stdout_fd: ?std.posix.fd_t = null,
    stderr_fd: ?std.posix.fd_t = null,
    /// Bytes accumulate over a single run; cleared on each start().
    stderr_buf: [1024]u8 = @splat(0),
    stderr_len: usize = 0,

    pub fn isRunning(self: *Runner) bool {
        return self.child != null;
    }

    /// `prompt` non-empty asks the engine for real text: it encodes the
    /// prompt instead of its synthetic token sequence, and streams the
    /// decoded output back as TokenText frames. Empty leaves the engine
    /// on its default path, where the capture is a pure timing run and
    /// nothing on stdout but reports.
    pub const RunOptions = struct {
        prompt: []const u8 = "",
        threads: u32 = 4,
        n_prompt: u32 = 16,
        n_generate: u32 = 32,
        /// Empty leaves the engine on its own dispatcher choice.
        kernel: []const u8 = "",
    };

    pub fn start(self: *Runner, bin: []const u8, model: []const u8, options: RunOptions) !void {
        if (self.child != null) self.stop();
        if (try hostMismatch(self.allocator, self.io, bin) != null) return error.EngineTierMismatch;
        var command: contract.Command = undefined;
        try command.init(bin, model, .{
            .threads = options.threads,
            .n_prompt = options.n_prompt,
            .n_generate = options.n_generate,
            .prompt = options.prompt,
            .kernel = options.kernel,
            .want_text = options.prompt.len > 0,
        });
        const argv = command.argv();
        // Pipe (not inherit) — the bench's alt-screen would otherwise
        // mix engine stderr into the rendered TUI; we drain it and
        // surface the first line on exit instead.
        const c = try process.spawn(self.io, .{
            .argv = argv,
            .stdout = .pipe,
            .stderr = .pipe,
        });

        self.child = c;
        self.term = null;
        self.terminal = null;
        self.deadline_ns = @import("time_compat").nanoTimestamp() + idle_ns;
        self.stdout_fd = if (c.stdout) |f| f.handle else null;
        self.stderr_fd = if (c.stderr) |f| f.handle else null;
        self.stderr_len = 0;
    }

    // Allow long runs as long as reports keep arriving. Once the engine
    // reports done or exits, bound the wait for the other end of the run.
    pub const idle_ns = 300 * std.time.ns_per_s;
    pub const finish_ns = 5 * std.time.ns_per_s;

    /// How the engine ended, or null while it runs. Its pipes stay open, for
    /// what it left in them. One that cannot be waited for has ended as
    /// `.unknown`.
    pub fn pollExit(self: *Runner) ?std.process.Child.Term {
        const child = &self.child.?;
        if (child.id == null) return self.term;
        self.term = process.poll(child) catch unknown: {
            child.id = null;
            break :unknown .{ .unknown = 0 };
        };
        return self.term;
    }

    pub fn closeStdout(self: *Runner) void {
        if (self.child.?.stdout) |file| file.close(self.io);
        self.child.?.stdout = null;
        self.stdout_fd = null;
    }

    fn closeStderr(self: *Runner) void {
        if (self.child.?.stderr) |file| file.close(self.io);
        self.child.?.stderr = null;
        self.stderr_fd = null;
    }

    /// One read per turn, even for a continuously writable engine. Keep
    /// only the prefix. stop() also calls this on a potentially quiet pipe.
    pub fn drainStderr(self: *Runner) void {
        const fd = self.stderr_fd orelse return;
        const poll = std.posix.POLL;
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = poll.IN, .revents = 0 }};
        if ((std.posix.poll(&fds, 0) catch return) == 0) return;
        if (fds[0].revents & (poll.IN | poll.HUP) == 0) return self.closeStderr();
        var scratch: [16 * 1024]u8 = undefined;
        const n = std.posix.read(fd, &scratch) catch return self.closeStderr();
        if (n == 0) return self.closeStderr();
        const keep = @min(n, self.stderr_buf.len - self.stderr_len);
        @memcpy(self.stderr_buf[self.stderr_len..][0..keep], scratch[0..keep]);
        self.stderr_len += keep;
    }

    /// Everything captured from the engine's stderr so far. Under
    /// `--report-binary` the engine's whole human banner lands here,
    /// which is what makes its build mode readable. Borrows `self`, as
    /// the two below do, until the next `start`.
    pub fn stderrText(self: *const Runner) []const u8 {
        return self.stderr_buf[0..self.stderr_len];
    }

    /// The engine's own `Build mode:` banner line, or null before the
    /// banner has arrived. An engine built without ReleaseFast
    /// produces timings that are not comparable to anything, and
    /// nothing else in the session can tell. Every engine is supplied,
    /// and `zzz` itself defaults to Debug.
    pub fn buildMode(self: *const Runner) ?[]const u8 {
        const marker = "Build mode:";
        const text = self.stderrText();
        const at = std.mem.indexOf(u8, text, marker) orelse return null;
        const rest = text[at + marker.len ..];
        const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        const mode = std.mem.trim(u8, rest[0..end], " \t\r");
        return if (mode.len > 0) mode else null;
    }

    /// First non-empty trimmed line of captured stderr, for building a
    /// useful "engine exited: <reason>" flash. Empty when nothing was
    /// captured.
    pub fn firstStderrLine(self: *const Runner) []const u8 {
        const text = self.stderr_buf[0..self.stderr_len];
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len > 0) return trimmed;
        }
        return "";
    }

    pub fn stop(self: *Runner) void {
        if (self.child) |*c| {
            // One final stderr drain in case the child wrote and
            // exited between poll iterations.
            self.drainStderr();
            self.closeStdout();
            self.closeStderr();
            // Without a grace, and with a limit on the wait for it: the
            // dashboard draws nothing meanwhile. One the kernel will not let
            // go of is left behind.
            process.end(c, self.io, 0) catch {
                process.cleanup_unverified.store(true, .release);
            };
            self.child = null;
            self.terminal = null;
        }
    }
};

/// An engine's tier and this Mac's, when they differ. Neither direction
/// runs: the engine's own feature guard refuses a build missing a feature
/// the CPU has, and a build using one the CPU lacks stops on an illegal
/// instruction.
pub const TierMismatch = struct {
    built: bundle.Tier,
    host: bundle.Tier,

    /// Why that engine cannot be used here. Static.
    pub fn reason(self: TierMismatch) []const u8 {
        return if (@intFromEnum(self.built) < @intFromEnum(self.host))
            "its feature guard would refuse every run"
        else
            "it would stop on an illegal instruction";
    }
};

/// The identity check `contract.check` makes, plus the engine's tier against
/// this Mac's. Null when they match, or when the engine or this machine does
/// not say.
pub fn hostMismatch(allocator: std.mem.Allocator, io: std.Io, bin: []const u8) !?TierMismatch {
    try std.Io.Dir.cwd().access(io, bin, .{ .execute = true });
    const info = try contract.queryInfo(allocator, io, &.{ bin, "bench-info" });
    defer allocator.free(info);
    try contract.validateInfo(allocator, info, .native);
    return mismatch(try bundle.engineTier(allocator, info), bundle.hostTier());
}

fn mismatch(built: ?bundle.Tier, host: ?bundle.Tier) ?TierMismatch {
    const engine = built orelse return null;
    const cpu = host orelse return null;
    return if (engine == cpu) null else .{ .built = engine, .host = cpu };
}

test "an engine runs on this Mac only at its exact tier" {
    // The packaged `apple_m1` engine on an M3 or later.
    const refused = mismatch(.dotprod, .i8mm).?;
    try std.testing.expectEqual(bundle.Tier.dotprod, refused.built);
    try std.testing.expectEqualStrings("its feature guard would refuse every run", refused.reason());
    // The i8mm engine on an M1 or M2.
    try std.testing.expectEqualStrings("it would stop on an illegal instruction", mismatch(.i8mm, .dotprod).?.reason());
    try std.testing.expectEqual(@as(?TierMismatch, null), mismatch(.i8mm, .i8mm));
    // An engine or a machine that does not say is not refused.
    try std.testing.expectEqual(@as(?TierMismatch, null), mismatch(null, .i8mm));
    try std.testing.expectEqual(@as(?TierMismatch, null), mismatch(.dotprod, null));
}

/// Shown when no engine was found. Relaunching cannot fix that: the tools
/// never build an engine, so the recovery is to name one.
pub const setup_hint = "no zzz engine found — pass --engine-bin PATH or set ZZZBENCH_ENGINE_BIN";

/// Prefer the runner supplied by the build launcher, then an installed
/// sibling, then this workspace's installed runner. Zig launches build
/// artifacts out of separate cache directories, so argv[0] alone is not
/// enough. Explicit --engine-bin is handled by the caller first. The path is
/// written to `buf`, and borrows it.
pub fn defaultBin(io: std.Io, argv0: []const u8, workspace: []const u8, bundled: ?[]const u8, buf: []u8) ?[]const u8 {
    if (bundled) |path| {
        return runnerAt(io, buf, "{s}", .{path});
    }
    if (std.fs.path.dirname(argv0)) |dir| {
        if (runnerAt(io, buf, "{s}/zzz", .{dir})) |found| return found;
    }
    return runnerAt(io, buf, "{s}/zig-out/bin/zzz", .{workspace});
}

/// One candidate, or null to move on to the next. A path too long for
/// `buf` is a miss like any other: a build-cache launch directory can
/// be far deeper than the workspace runner it would otherwise shadow.
fn runnerAt(io: std.Io, buf: []u8, comptime fmt: []const u8, args: anytype) ?[]const u8 {
    const candidate = std.fmt.bufPrint(buf, fmt, args) catch return null;
    return if (executable(io, candidate)) candidate else null;
}

fn executable(io: std.Io, path: []const u8) bool {
    const dir = std.Io.Dir.cwd();
    const stat = dir.statFile(io, path, .{}) catch return false;
    if (stat.kind != .file) return false;
    dir.access(io, path, .{ .execute = true }) catch return false;
    return true;
}

test "local runner resolves a build-cache launch and respects bundled and installed paths" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "zig-out/bin");
    const workspace = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer std.testing.allocator.free(workspace);
    const installed = try std.fmt.allocPrint(std.testing.allocator, "{s}/zig-out/bin/zzz", .{workspace});
    defer std.testing.allocator.free(installed);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(defaultBin(io, ".zig-cache/o/tui/zzzbench", workspace, null, &buf) == null);
    const file = try tmp.dir.createFile(io, "zig-out/bin/zzz", .{ .permissions = .fromMode(0o755) });
    file.close(io);
    try std.testing.expectEqualStrings(installed, defaultBin(io, ".zig-cache/o/tui/zzzbench", workspace, null, &buf).?);
    try std.testing.expectEqualStrings(installed, defaultBin(io, "zzzbench", "/missing-workspace", installed, &buf).?);
    const argv0 = try std.fmt.allocPrint(std.testing.allocator, "{s}/zig-out/bin/zzzbench", .{workspace});
    defer std.testing.allocator.free(argv0);
    try std.testing.expectEqualStrings(installed, defaultBin(io, argv0, "/missing-workspace", null, &buf).?);
    try std.testing.expect(defaultBin(io, "zzzbench", "/missing-workspace", workspace, &buf) == null);
    try std.testing.expect(defaultBin(io, argv0, workspace, "/missing-explicit-engine", &buf) == null);
    // A sibling path that overflows the buffer is skipped, not fatal:
    // the workspace runner behind it still resolves.
    const deep_argv0 = "/" ++ "d" ** 512 ++ "/zzzbench";
    try std.testing.expectEqualStrings(installed, defaultBin(io, deep_argv0, workspace, null, buf[0..installed.len]).?);
}

test "parseSpec splits a trimmed name from its rate" {
    const Case = struct { spec: []const u8, name: []const u8, tok_s: f32 };
    for ([_]Case{
        .{ .spec = "zzz:20.41", .name = "zzz", .tok_s = 20.41 },
        .{ .spec = " llama.cpp :5", .name = "llama.cpp", .tok_s = 5 },
        .{ .spec = "a:.5", .name = "a", .tok_s = 0.5 },
        .{ .spec = "a:2e1", .name = "a", .tok_s = 20 },
        .{ .spec = "a:3.4028234e38", .name = "a", .tok_s = std.math.floatMax(f32) },
    }) |case| {
        const engine = parseSpec(case.spec).?;
        try std.testing.expectEqualStrings(case.name, engine.name);
        try std.testing.expectEqual(case.tok_s, engine.tok_s);
    }
}

test "parseSpec refuses a missing name and anything that is not a rate" {
    for ([_][]const u8{
        "",             "zzz",       "zzz:",      "zzz:fast",  "zzz:20 tok/s",
        // No name, or only blanks.
        ":20",          "  :20",     "\t:20",
        // Numbers, but not finite ones above zero.
            "zzz:0",     "zzz:-0",
        "zzz:-5",       "zzz:inf",   "zzz:-inf",  "zzz:+Inf",  "zzz:nan",
        "zzz:infinity",
        // Finite as written, but infinite or zero as the f32 it is kept in.
        "zzz:1e39",  "zzz:1e400", "zzz:1e-60",
        // Zig number syntax nobody means as a rate.
        "zzz:1_000",
        "zzz:0x14",     "zzz:0x1p4",
    }) |spec| {
        if (parseSpec(spec)) |engine| {
            std.debug.print("accepted '{s}' as {d} tok/s\n", .{ spec, engine.tok_s });
            return error.TestUnexpectedResult;
        }
    }
}

test "the four run states are distinguished, not collapsed" {
    var p = Progress{};
    try std.testing.expectEqual(State.never_ran, p.state());
    try std.testing.expect(!p.isRunning());

    p.have_report = true;
    p.phase = phase_prefill;
    try std.testing.expectEqual(State.running, p.state());
    p.phase = phase_decode;
    try std.testing.expectEqual(State.running, p.state());
    try std.testing.expect(p.isRunning());

    p.phase = phase_done;
    p.decode_tok_s = 59.44;
    // A complete run also has tokens behind its rate; see the
    // zero-token case below for why the two are checked together.
    p.token_index = 32;
    try std.testing.expectEqual(State.complete, p.state());
    try std.testing.expect(!p.isRunning());
}

test "a requested comparison run is active before reports and repeated requests preserve progress" {
    var progress: Progress = .{};
    progress.markStarted(64);
    try std.testing.expect(progress.isRunning());
    try std.testing.expect(!progress.have_report);
    try std.testing.expectEqualStrings("starting", progress.activityLabel());
    var report = std.mem.zeroes(proto.EngineReport);
    report.phase = phase_prefill;
    report.tokens_total = 64;
    progress.update(report);
    try std.testing.expectEqualStrings("prefill", progress.activityLabel());
    report.phase = phase_decode;
    report.token_index = 10;
    report.decode_tok_s = 2.5;
    progress.update(report);
    progress.markStarted(128);
    try std.testing.expectEqual(@as(u32, 10), progress.token_index);
    try std.testing.expectEqual(@as(u32, 64), progress.tokens_total);
    try std.testing.expectEqualStrings("decoding", progress.activityLabel());
    report.phase = phase_done;
    report.token_index = 64;
    progress.update(report);
    try std.testing.expectEqual(State.complete, progress.state());
    progress.markStarted(32);
    try std.testing.expectEqualStrings("starting", progress.activityLabel());
    try std.testing.expectEqual(@as(u32, 0), progress.token_index);
    progress.markFailed();
    try std.testing.expectEqual(State.failed, progress.state());
}

test "a final report carrying no rate is a failure, not a completion" {
    // What a probe synthesizes when its engine exits without sending
    // phase 2: the terminator fires so the bench stops waiting, but
    // every measurement in it is zero. Read by phase alone this is a
    // finished benchmark whose answer was 0.00 tok/s.
    var p = Progress{};
    p.update(.{
        .phase = phase_done,
        .ts_ns = 1_200_000_000,
        .token_index = 0,
        .tokens_total = 0,
        .decode_tok_s = 0,
        .prefill_tok_s = 0,
    });
    try std.testing.expectEqual(State.failed, p.state());
    try std.testing.expect(!p.isRunning());
}

test "a locally killed engine does not pass for a finished one" {
    // The bench forces its own terminator when a host-local engine
    // dies mid-run. Without the flag, the last partial running average
    // it happened to receive would be captioned as the run average.
    var p = Progress{};
    p.update(.{
        .phase = phase_decode,
        .ts_ns = 400_000_000,
        .token_index = 12,
        .tokens_total = 60,
        .decode_tok_s = 30.0,
        .prefill_tok_s = 0,
    });
    try std.testing.expectEqual(State.running, p.state());
    p.markFailed();
    try std.testing.expectEqual(State.failed, p.state());
    try std.testing.expect(!p.isRunning());
}

test "a failed run before any report is still a failure, not a fresh session" {
    var p = Progress{};
    p.markFailed();
    try std.testing.expectEqual(State.failed, p.state());
}

test "a run that survives a dropped connection is not left marked failed" {
    // The primary probe's socket blips mid-run, so the bench writes the
    // run off. The probe reconnects and the same run reports again.
    var p = Progress{};
    p.markStarted(64);
    p.update(.{ .phase = phase_decode, .ts_ns = 400_000_000, .token_index = 12, .tokens_total = 64, .decode_tok_s = 30.0, .prefill_tok_s = 0 });
    p.markFailed();
    try std.testing.expectEqual(State.failed, p.state());
    p.update(.{ .phase = phase_decode, .ts_ns = 800_000_000, .token_index = 24, .tokens_total = 64, .decode_tok_s = 30.0, .prefill_tok_s = 0 });
    try std.testing.expectEqual(State.running, p.state());
    p.update(.{ .phase = phase_done, .ts_ns = 2_100_000_000, .token_index = 64, .tokens_total = 64, .decode_tok_s = 30.5, .prefill_tok_s = 0 });
    try std.testing.expectEqual(State.complete, p.state());
}

test "an abandoned run's reports are dropped until its terminal report frees the device" {
    const decoding: proto.EngineReport = .{ .phase = phase_decode, .ts_ns = 400_000_000, .token_index = 12, .tokens_total = 64, .decode_tok_s = 30.0, .prefill_tok_s = 0 };
    var done = decoding;
    done.phase = phase_done;
    done.token_index = 64;

    var p = Progress{};
    p.markStarted(64);
    p.markAbandoned();
    try std.testing.expectEqual(State.failed, p.state());
    // The device is still running the old request. Drawn, this would be
    // the old model's rate under whatever was asked for since.
    try std.testing.expect(!p.take(decoding));
    try std.testing.expect(!p.have_report);
    // Clearing the result for the next `r` does not free the device.
    p.reset();
    try std.testing.expect(p.abandoned);
    try std.testing.expectEqual(State.failed, p.state());
    try std.testing.expect(!p.take(decoding));
    // Its terminal report does — and is itself not a result.
    try std.testing.expect(!p.take(done));
    try std.testing.expect(!p.abandoned);
    try std.testing.expectEqual(State.never_ran, p.state());
    try std.testing.expect(p.take(decoding));
    try std.testing.expectEqual(State.running, p.state());

    // A dropped connection takes the terminal report with it.
    var lost = Progress{};
    lost.markAbandoned();
    lost.connectionLost();
    lost.reset();
    try std.testing.expectEqual(State.never_ran, lost.state());
}

test "elapsed seconds and the headline rate agree with the token count" {
    // The engine derives `decode_tok_s` as tokens / elapsed, so a
    // reader must be able to divide the two numbers on screen and get
    // the third back.
    var p = Progress{};
    p.update(.{
        .phase = phase_done,
        .ts_ns = 538_400_000,
        .token_index = 32,
        .tokens_total = 32,
        .decode_tok_s = 59.44,
        .prefill_tok_s = 0,
    });
    const derived = @as(f64, @floatFromInt(p.producedTokens())) / p.elapsedSeconds();
    try std.testing.expectApproxEqAbs(@as(f64, 59.44), derived, 0.01);
}

test "a rate is finite and above zero, and stays so as an f32" {
    const largest = std.math.floatMax(f32);
    const smallest = std.math.floatTrueMin(f32);
    for ([_]f32{ 7.5, largest, smallest }) |rate| try std.testing.expect(validTokS(rate));
    for ([_]f32{ 0, -0.0, -7.5, std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |rate| {
        try std.testing.expect(!validTokS(rate));
    }
    // An f64 answers to the same limits: one that would turn into infinity
    // or zero in a report or on screen is no rate either.
    for ([_]f64{ 7.5, largest, smallest }) |rate| try std.testing.expect(validTokS(rate));
    for ([_]f64{ 0, -7.5, std.math.nan(f64), std.math.inf(f64), 1e39, 1e300, 1e-60 }) |rate| {
        try std.testing.expect(!validTokS(rate));
    }
}

test "progress keeps a report's rates only when they are rates" {
    var p = Progress{};
    var report: proto.EngineReport = .{
        .phase = phase_decode,
        .ts_ns = 1,
        .token_index = 1,
        .tokens_total = 64,
        .decode_tok_s = 30,
        .prefill_tok_s = 120,
    };
    p.update(report);
    try std.testing.expectEqual(@as(f32, 30), p.decode_tok_s);
    try std.testing.expectEqual(@as(f32, 120), p.prefill_tok_s);
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), -30, 0 }) |bad| {
        report.decode_tok_s = bad;
        report.prefill_tok_s = bad;
        report.phase = phase_decode;
        p.update(report);
        try std.testing.expectEqual(@as(f32, 0), p.decode_tok_s);
        try std.testing.expectEqual(@as(f32, 0), p.prefill_tok_s);
        // A run that ends on one has no result.
        report.phase = phase_done;
        p.update(report);
        try std.testing.expectEqual(State.failed, p.state());
    }
}

test "stopping an engine that ignores the request ends and reaps it" {
    const io = std.testing.io;
    var tool: StandIn = try .init("engine", "trap '' TERM; echo ready; exec sleep 30");
    defer tool.deinit();
    var runner: Runner = .{ .allocator = std.testing.allocator, .io = io };
    runner.child = try process.spawn(io, .{ .argv = &.{"engine"}, .environ_map = &tool.environ, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe });
    defer runner.stop();
    var ready: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try std.posix.read(runner.child.?.stdout.?.handle, &ready));
    const started = process.now();
    runner.stop();
    try std.testing.expect(process.now() - started < std.time.ns_per_s);
    try std.testing.expect(!runner.isRunning());
    try tool.expectNothingLeft();
}

test "an engine's exit is kept, and one that cannot be waited for ends as unknown" {
    const io = std.testing.io;
    var tool: StandIn = try .init("engine", "echo ready; exit 3");
    defer tool.deinit();
    for ([_]struct { reaped_elsewhere: bool, term: std.process.Child.Term }{
        .{ .reaped_elsewhere = false, .term = .{ .exited = 3 } },
        .{ .reaped_elsewhere = true, .term = .{ .unknown = 0 } },
    }) |case| {
        var runner: Runner = .{ .allocator = std.testing.allocator, .io = io };
        runner.child = try process.spawn(io, .{ .argv = &.{"engine"}, .environ_map = &tool.environ, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe });
        defer runner.stop();
        if (case.reaped_elsewhere) {
            var other = runner.child.?;
            _ = try process.wait(&other, io, .within(10 * std.time.ns_per_s));
        }
        const limits: process.Limits = .within(10 * std.time.ns_per_s);
        while (runner.pollExit() == null) {
            try limits.check();
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        try std.testing.expectEqual(case.term, runner.pollExit().?);
        // Its last words are still in the pipe.
        var said: [6]u8 = undefined;
        try std.testing.expectEqual(said.len, try std.posix.read(runner.child.?.stdout.?.handle, &said));
        try std.testing.expectEqualStrings("ready\n", &said);
    }
}

test "the build mode is read out of the engine's own banner" {
    var runner: Runner = .{ .allocator = std.testing.allocator, .io = undefined };
    const banner =
        "Kernel flag:    auto\n" ++
        "Build mode:     Debug\n" ++
        "dotprod runtime: true\n";
    @memcpy(runner.stderr_buf[0..banner.len], banner);
    runner.stderr_len = banner.len;
    try std.testing.expectEqualStrings("Debug", runner.buildMode().?);
}

test "no banner yet reads as unknown rather than as a fast build" {
    var runner: Runner = .{ .allocator = std.testing.allocator, .io = undefined };
    try std.testing.expectEqual(@as(?[]const u8, null), runner.buildMode());

    const partial = "zzz-decode-iter v0.1.0\n";
    @memcpy(runner.stderr_buf[0..partial.len], partial);
    runner.stderr_len = partial.len;
    try std.testing.expectEqual(@as(?[]const u8, null), runner.buildMode());
}

test "a run that decoded nothing is a failure, whatever rate it reports" {
    // What a harness produces when the model emits EOS at the first
    // step and the rate is computed anyway: zero tokens, essentially
    // zero elapsed, and a division between them. The dashboard drew
    // that as `9999 tok/s` for LFM2.5-350M before this gate existed.
    var p = Progress{};
    p.update(.{
        .phase = phase_done,
        .ts_ns = 400_000,
        .token_index = 0,
        .tokens_total = 32,
        .decode_tok_s = 250_000,
        .prefill_tok_s = 41.7,
    });
    try std.testing.expectEqual(State.failed, p.state());
    try std.testing.expect(!p.isRunning());
}
