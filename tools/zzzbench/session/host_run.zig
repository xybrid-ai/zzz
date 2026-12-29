//! The engine this Mac runs itself, for a session whose primary is this Mac
//! or whose probes have no engine of their own.
//!
//! A run is over when its final report, the end of its stdout and a clean
//! exit have all been seen. Until then its result is held back here, and a
//! run missing any of the three has none.

const std = @import("std");
const proto = @import("proto");

const engine_mod = @import("../engine.zig");
const wire = @import("../wire.zig");
const RunPolicy = @import("../run_policy.zig").RunPolicy;

/// Engine reports arrive faster than renders when a slow terminal
/// gates the loop through stdout backpressure. A one-frame buffer
/// drained 64 B per cycle falls minutes behind and the TUI replays a
/// long-dead run; this holds a burst and the drain loop catches up.
const report_burst_frames: usize = 64;

/// Owns the child process and both its pipes. Only the event loop's thread
/// may touch it.
pub const HostRun = struct {
    /// The executable, or "" when none was found. Borrowed from the command
    /// line, the environment or the process arena.
    engine_bin: []const u8,
    /// The model file it is given, or "" until one is chosen. Borrowed from
    /// the command line, or from the session's `selection`, which must then
    /// outlast it.
    engine_model: []const u8,
    runner: engine_mod.Runner,
    /// Set once the engine's build mode has been reported, so a
    /// long session does not repeat the warning every poll.
    warned_build_mode: bool = false,

    /// Burst buffer for the engine's stdout. Sized to hold a
    /// run of reports *and* at least one whole frame of any kind — a
    /// buffer smaller than the largest legal frame would stall the pump
    /// on a frame it could never assemble.
    report_buf: [@max(report_burst_frames * @sizeOf(proto.EngineReport), proto.max_frame_bytes)]u8 align(@alignOf(proto.TelemetryFrame)) = undefined,
    report_pos: usize = 0,

    /// What one `pump` came to.
    pub const Turn = union(enum) {
        /// Nothing to redraw for.
        quiet,
        /// The sink took something that shows.
        progressed,
        /// The run is over, and this is its result.
        finished: proto.EngineReport,
        /// The run was ended without a result. What to say of it: the first
        /// line of the engine's stderr, else what was wrong. Valid until the
        /// next `start`.
        failed: []const u8,
    };

    pub fn deinit(self: *HostRun) void {
        self.runner.stop();
    }

    /// Whether there is both an engine and a model to run it on.
    pub fn isReady(self: *const HostRun) bool {
        return self.engine_bin.len > 0 and self.engine_model.len > 0;
    }

    pub fn isRunning(self: *HostRun) bool {
        return self.runner.isRunning();
    }

    pub fn start(self: *HostRun, policy: RunPolicy, prompt: []const u8) !void {
        // A run that was stopped may have left part of a frame.
        self.report_pos = 0;
        try self.runner.start(self.engine_bin, self.engine_model, .{
            .prompt = prompt,
            .threads = policy.threads,
            .n_prompt = policy.n_prompt,
            .n_generate = policy.n_generate,
            .kernel = if (policy.kernel == .auto) "" else policy.kernel.label(),
        });
    }

    /// End the run, if there is one. Nothing of it can arrive late.
    pub fn stop(self: *HostRun) void {
        self.runner.stop();
    }

    /// The engine's build mode, once, when it is not a ReleaseFast build.
    ///
    /// The engine is a supplied binary, and `zzz` defaults to Debug,
    /// so a bare `zig build` leaves exactly the engine this catches at
    /// `zig-out/bin/zzz`. A Debug binary benched against a phone is not
    /// a comparison, and nothing else in the session could tell. Host
    /// only: an Android engine's banner goes to the probe's stderr.
    pub fn slowBuildMode(self: *HostRun) ?[]const u8 {
        if (self.warned_build_mode) return null;
        const mode = self.runner.buildMode() orelse return null;
        self.warned_build_mode = true;
        return if (std.mem.eql(u8, mode, "ReleaseFast")) null else mode;
    }

    /// Serve a run that is live. `revents` is what `poll` returned for its
    /// stdout, 0 when that was not polled.
    ///
    /// A terminal report, stdout EOF and a successful exit are independent
    /// events. Keep the result out of progress, flashes and race history until
    /// all three agree. Read at most one burst per poll turn.
    ///
    /// `sink` takes what a run says before its result: `report` each report
    /// but the final one, and `text` generated text, saying whether it shows.
    pub fn pump(self: *HostRun, revents: i16, now_ns: i128, sink: anytype) Turn {
        const runner = &self.runner;
        if (now_ns >= runner.deadline_ns) return self.fail("timed out");
        const was_finishing = runner.term != null or runner.terminal != null;
        runner.drainStderr();
        const term = runner.pollExit();

        var dirty = false;
        const poll = std.posix.POLL;
        if (runner.stdout_fd) |fd| {
            if (revents & (poll.ERR | poll.NVAL) != 0) return self.fail("stdout error");
            // HUP may still have buffered data, including a partial last frame.
            if (revents & (poll.IN | poll.HUP) != 0) {
                const n = std.posix.read(fd, self.report_buf[self.report_pos..]) catch
                    return self.fail("stdout read failed");
                if (n == 0) {
                    runner.closeStdout();
                    if (self.report_pos != 0) return self.fail("truncated stdout frame");
                    if (runner.terminal == null) return self.fail("missing final report");
                } else {
                    self.report_pos += n;
                    dirty = self.drainReports(sink) catch return self.fail("invalid stdout report");
                    if (term == null and runner.terminal == null) runner.deadline_ns = now_ns + engine_mod.Runner.idle_ns;
                }
            }
        }
        // The first completion event replaces the idle deadline. Neither
        // buffered output nor the other event starts a second window.
        if (!was_finishing and (term != null or runner.terminal != null)) {
            runner.deadline_ns = now_ns + engine_mod.Runner.finish_ns;
        }
        if (term) |result| {
            switch (result) {
                .exited => |code| if (code != 0) return self.fail("nonzero exit"),
                .signal => return self.fail("terminated by signal"),
                else => return self.fail("could not verify exit"),
            }
            if (runner.stdout_fd == null) {
                const report = runner.terminal.?;
                runner.stop();
                return .{ .finished = report };
            }
        }
        return if (dirty) .progressed else .quiet;
    }

    fn fail(self: *HostRun, message: []const u8) Turn {
        self.runner.stop();
        self.report_pos = 0;
        const reason = self.runner.firstStderrLine();
        return .{ .failed = if (reason.len > 0) reason else message };
    }

    /// Process every complete frame the last read buffered. Handling one
    /// per poll cycle falls behind a fast engine when renders gate the
    /// loop.
    ///
    /// Reports and generated text are interleaved, so this reads them with
    /// the dispatcher the socket path uses: a fixed stride over a stream
    /// with a variable-length frame in it doesn't misread one frame, it
    /// loses the phase of every frame after.
    fn drainReports(self: *HostRun, sink: anytype) error{InvalidReport}!bool {
        var dirty = false;
        while (true) {
            const frame = wire.extractFrame(&self.report_buf, &self.report_pos);
            switch (frame) {
                .none => return dirty,
                .desync => return error.InvalidReport,
                .engine_report => |rep| {
                    if (rep.version != 1 or rep.phase > engine_mod.phase_done or self.runner.terminal != null)
                        return error.InvalidReport;
                    if (rep.phase == engine_mod.phase_done) {
                        if (rep.token_index == 0 or rep.token_index > rep.tokens_total or rep.ts_ns == 0 or
                            !engine_mod.validTokS(rep.decode_tok_s)) return error.InvalidReport;
                        self.runner.terminal = rep;
                    } else {
                        sink.report(rep);
                        dirty = true;
                    }
                },
                .token_text => |chunk| dirty = sink.text(chunk) or dirty,
                // Only the probe can send telemetry, hello and hardware frames.
                else => return error.InvalidReport,
            }
        }
    }
};

const run_test = @import("test_support.zig").RunTest;
const time_compat = @import("time_compat");

const TestSink = struct {
    reports: [4]proto.EngineReport = undefined,
    len: usize = 0,
    text_buf: [64]u8 = undefined,
    text_len: usize = 0,

    pub fn report(self: *TestSink, rep: proto.EngineReport) void {
        self.reports[self.len] = rep;
        self.len += 1;
    }

    pub fn text(self: *TestSink, chunk: wire.TokenText) bool {
        const piece = chunk.slice();
        @memcpy(self.text_buf[self.text_len..][0..piece.len], piece);
        self.text_len += piece.len;
        return true;
    }

    /// Serve `run` until it is over.
    fn outlast(self: *TestSink, run: *HostRun) !HostRun.Turn {
        const deadline_ns = time_compat.nanoTimestamp() + 5 * std.time.ns_per_s;
        while (time_compat.nanoTimestamp() < deadline_ns) {
            var fds = [_]std.posix.pollfd{
                .{ .fd = run.runner.stdout_fd orelse -1, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = run.runner.stderr_fd orelse -1, .events = std.posix.POLL.IN, .revents = 0 },
            };
            _ = try std.posix.poll(&fds, 10);
            const turn = run.pump(fds[0].revents, time_compat.nanoTimestamp(), self);
            switch (turn) {
                .quiet, .progressed => try std.testing.expect(run.isRunning()),
                .finished, .failed => return turn,
            }
        }
        return error.ChildTimeout;
    }
};

test "a host run passes on what comes before its result, and the result once it has ended well" {
    const decoding: proto.EngineReport = .{ .phase = engine_mod.phase_decode, .ts_ns = 1, .token_index = 1, .tokens_total = 32, .decode_tok_s = 30, .prefill_tok_s = 128 };
    // One chunk of two bytes, padded to eight.
    const chunk = "printf 'Tzzz\\001\\000\\000\\000\\000\\000\\000\\000\\002\\000\\000\\000hi\\000\\000\\000\\000\\000\\000'; ";
    comptime std.debug.assert(proto.token_text_magic == std.mem.readInt(u32, "Tzzz", .little));
    var fixture = try run_test.scriptedEngine(comptime run_test.emit(decoding) ++ chunk ++ run_test.done ++ "exit 0");
    defer fixture.deinit();
    var run: HostRun = .{ .engine_bin = fixture.path, .engine_model = "/models/any.gguf", .runner = .{ .allocator = std.testing.allocator, .io = std.testing.io } };
    defer run.deinit();
    try std.testing.expect(run.isReady());

    try run.start(.{}, "");
    var sink: TestSink = .{};
    const turn = try sink.outlast(&run);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&run_test.final_report), std.mem.asBytes(&turn.finished));
    try std.testing.expectEqual(@as(usize, 1), sink.len);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&decoding), std.mem.asBytes(&sink.reports[0]));
    try std.testing.expectEqualStrings("hi", sink.text_buf[0..sink.text_len]);
    try std.testing.expect(!run.isRunning());
}

test "a host run without a result says why, in the engine's own words if it had any" {
    var sink: TestSink = .{};
    for ([_]struct { body: []const u8, reason: []const u8 }{
        .{ .body = "printf '\\nno such model\\nmore\\n' >&2; exit 3", .reason = "no such model" },
        .{ .body = "exit 0", .reason = "missing final report" },
        .{ .body = "printf 'junk'; exec sleep 5", .reason = "invalid stdout report" },
        .{ .body = run_test.done ++ "exec 1>&-; kill -KILL $$", .reason = "terminated by signal" },
        // Leaves half a frame behind for the run after it.
        .{ .body = run_test.done ++ "printf 'Rzzz123456789'; exec 1>&-; exec sleep 5", .reason = "truncated stdout frame" },
    }) |case| {
        errdefer std.debug.print("with {s}\n", .{case.reason});
        var fixture = try run_test.scriptedEngine(case.body);
        defer fixture.deinit();
        var run: HostRun = .{ .engine_bin = fixture.path, .engine_model = "/models/any.gguf", .runner = .{ .allocator = std.testing.allocator, .io = std.testing.io } };
        defer run.deinit();
        try run.start(.{}, "");
        try std.testing.expectEqualStrings(case.reason, (try sink.outlast(&run)).failed);
        try std.testing.expect(!run.isRunning());
        try std.testing.expectEqual(@as(usize, 0), run.report_pos);
    }
    try std.testing.expectEqual(@as(usize, 0), sink.len);
}

test "a host run stopped inside a frame leaves nothing of it for the next" {
    var fixture = try run_test.scriptedEngine(run_test.done ++ "exit 0");
    defer fixture.deinit();
    var run: HostRun = .{ .engine_bin = fixture.path, .engine_model = "/models/any.gguf", .runner = .{ .allocator = std.testing.allocator, .io = std.testing.io } };
    defer run.deinit();
    try run.start(.{}, "");
    run.report_buf[0..4].* = "Rzzz".*;
    run.report_pos = 4;
    run.stop();
    try std.testing.expect(!run.isRunning());

    try run.start(.{}, "");
    var sink: TestSink = .{};
    try std.testing.expectEqual(run_test.final_report.decode_tok_s, (try sink.outlast(&run)).finished.decode_tok_s);
}
