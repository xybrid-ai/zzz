//! Comparison commands: the headless `compare` and the dashboard's `--vs`.
//!
//! Both prepare, measure and record the same comparison the same way, and
//! differ only in what they show of it.

const std = @import("std");
const proto = @import("proto");
const tui = @import("tuiz");

const cli = @import("cli.zig");
const json = @import("comparison/json.zig");
const live_mod = @import("comparison/live.zig");
const plan_mod = @import("comparison/plan.zig");
const prepare = @import("comparison/prepare.zig");
const ProbeTransport = @import("comparison/probe_transport.zig").ProbeTransport;
const receipt_mod = @import("comparison/receipt.zig");
const result_mod = @import("comparison/result.zig");
const host_engine = @import("host_engine.zig");
const keys = @import("keys.zig");
const run = @import("comparison/run.zig");
const table = @import("comparison/table.zig");
const tty = @import("tty.zig");
const comparison_screen = @import("ui/comparison_screen.zig");

/// What a comparison shows: itself while it runs and then its table, or only
/// its numbers once it is over.
pub const View = enum { screen, table, json };

/// Measures the engines of `wanted` against zzz on one device. `argv0` is the
/// bench's own name, for finding the engine installed with it.
///
/// The probe must be running with `--allow-exec` already, but for one at an
/// `ssh:HOST`, which is staged. It serves one client at a time, so a
/// comparison never shares its device with a dashboard.
pub fn compareEngines(init: std.process.Init, argv0: []const u8, wanted: cli.Comparison, view: View) !cli.ExitStatus {
    const workspace_path = std.process.currentPathAlloc(init.io, init.gpa) catch |err| {
        tty.diag("zzzbench compare: cannot tell the current directory: {s}\n", .{@errorName(err)});
        return .setup;
    };
    defer init.gpa.free(workspace_path);
    const engine = host_engine.find(init, argv0, workspace_path, wanted.engine_bin) orelse return .setup;
    var opts = wanted;
    opts.engine_bin = engine.path;
    opts.engine_bin_override = engine.named;
    return runComparison(init, workspace_path, opts, view) catch |err| {
        reportError(err);
        return .setup;
    };
}

/// An error means that it could not run, or not print its result. The status says
/// whether there is a number in that result.
fn runComparison(init: std.process.Init, workspace_path: []const u8, opts: cli.Comparison, view: View) !cli.ExitStatus {
    const arena = init.arena.allocator();
    var prepared = try prepare.prepareComparison(init.gpa, arena, init.io, init.environ_map, workspace_path, opts);
    defer prepared.deinit();
    var receipt = try prepared.startReceipt(init.gpa, init.io);
    defer receipt.deinit();
    const result = switch (view) {
        .screen => try runOnScreen(init.gpa, arena, init.io, &prepared, &receipt),
        .table, .json => measured: {
            var transport = prepared.transport();
            transport.busy_notice = ProbeTransport.waitingNotice(&prepared.plan.device);
            const result = try run.execute(init.gpa, arena, prepared.plan, transport.transport(), receipt.recorder());
            try receipt.writeResult(result);
            break :measured result;
        },
    };
    // After a screen too, which takes with it all that was on it.
    try printResult(init.io, result, receipt, if (view == .json) .json else .table);
    return if (result.anyRate()) .success else .failed;
}

/// Runs the comparison behind a screen that shows it, and leaves the screen
/// before it returns. The result, its receipt written, is `arena`'s.
fn runOnScreen(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    prepared: *prepare.PreparedComparison,
    receipt: *receipt_mod.Receipt,
) !result_mod.Result {
    var live: live_mod.LiveComparison = .{ .io = io, .receipt = receipt };
    live.seed(prepared.plan);

    const has_keys = try tty.enterScreen(.stdout);
    defer tty.leaveScreen();

    var worker: live_mod.Worker = .{
        .gpa = gpa,
        .arena = arena,
        .plan = prepared.plan,
        .transport = prepared.transport(),
        .live = &live,
    };
    const thread = try std.Thread.spawn(.{}, live_mod.Worker.work, .{&worker});
    // Returns once the worker has ended, and has no other way out: the worker
    // uses `live`, the receipt and the connection until then.
    drawUntilEnded(io, &live, has_keys);
    thread.join();

    if (worker.failure) |err| return err;
    const result = worker.result.?;
    try receipt.writeResult(result);

    live.markDone(result);
    if (has_keys) drawUntilKey(&live) else comparison_screen.render(live.snapshot()) catch {};
    return result;
}

/// Only draws the run and reads keys, so a slow terminal never stalls a
/// measurement. A frame that cannot be drawn is no reason to abandon one.
fn drawUntilEnded(io: std.Io, live: *live_mod.LiveComparison, keys_readable: bool) void {
    var typed: keys.Splitter = .{};
    while (true) {
        comparison_screen.render(live.snapshot()) catch {};
        if (live.runEnded()) return;
        if (keys_readable and readStopKey(&typed)) live.requestStop();
        std.Io.sleep(io, .fromMilliseconds(turn_ms), .awake) catch {};
    }
}

/// Between two looks at the keys and the size of the terminal.
const turn_ms = 100;

/// Shows the finished comparison until a key is pressed, laid out again for a
/// terminal that changed its size.
fn drawUntilKey(live: *live_mod.LiveComparison) void {
    var pfd = [_]std.posix.pollfd{.{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 }};
    var drawn_for: ?std.posix.winsize = null;
    // Bounded: a comparison left running on a desk should not hold the
    // alternate screen forever.
    for (0..120 * std.time.ms_per_s / turn_ms) |turn| {
        const size = tui.terminal.size();
        if (turn == 0 or !std.meta.eql(size, drawn_for)) comparison_screen.render(live.snapshot()) catch {};
        drawn_for = size;
        if (std.posix.poll(&pfd, turn_ms) catch return != 0) return;
    }
}

/// The numbers on stdout, then on stderr what could not be saved of them: a
/// comparison that lost its receipt is still one that was measured.
fn printResult(io: std.Io, result: result_mod.Result, receipt: receipt_mod.Receipt, format: enum { table, json }) !void {
    // Also when stdout takes no more, as in `zzzbench compare | head`.
    defer tty.diag("{f}", .{std.fmt.alt(receipt, .writeLost)});
    var stdout_buffer: [8192]u8 = undefined;
    var stdout = tty.output(io, &stdout_buffer);
    switch (format) {
        .json => try json.writeResult(&stdout.interface, result),
        .table => {
            try table.write(&stdout.interface, result);
            if (receipt.dir != null) try stdout.interface.print("\nreceipt  {f}\n", .{tty.safe(receipt.root)});
        },
    }
    try stdout.interface.flush();
}

fn readStopKey(typed: *keys.Splitter) bool {
    var buf: [64]u8 = undefined;
    // A terminal that cannot be read has no key to give.
    const n = std.posix.read(std.posix.STDIN_FILENO, &buf) catch 0;
    return stopRequested(typed, buf[0..n]);
}

/// Whether what was typed since the last call asks for a stop: `q`, Ctrl-C or
/// Escape. An ESC that ends a read is Escape once the next read finds nothing.
/// The two are a turn of `drawUntilEnded` apart, which is long enough for the
/// rest of an arrow key, and a stop loses nothing by it: it waits for the
/// repetition that is running.
fn stopRequested(typed: *keys.Splitter, bytes: []const u8) bool {
    if (bytes.len == 0) return typed.settle();
    for (bytes) |byte| {
        const input = typed.take(byte) orelse continue;
        if (input.key() == .cancel) return true;
    }
    return false;
}

test "only q, Ctrl-C and Escape stop a comparison" {
    for ([_][]const u8{
        // Up, Home and Ctrl-Right; F1 and Shift-F2; Alt-q; other keys; none.
        "\x1b[A", "\x1b[H", "\x1b[1;5C", "\x1bOP", "\x1b[1;2Q", "\x1bq", "x", " \r", "",
    }) |sent| {
        // Read whole, and split in two at every byte.
        for (0..sent.len + 1) |cut| {
            var typed: keys.Splitter = .{};
            for ([_][]const u8{ sent[0..cut], sent[cut..], "" }) |bytes| {
                try std.testing.expect(!stopRequested(&typed, bytes));
            }
        }
    }
    // The start of a sequence stops nothing, and neither does its end, much
    // later.
    var typed: keys.Splitter = .{};
    for ([_][]const u8{ "\x1b[1;2", "", "", "Q" }) |bytes| try std.testing.expect(!stopRequested(&typed, bytes));

    for ([_][]const u8{ "q", "Q", "\x03", "\x1b[Aq", "\x1b[1;2Qq", "\x1b[\x03" }) |sent| {
        typed = .{};
        try std.testing.expect(stopRequested(&typed, sent));
    }
    // Escape, pressed once, and held down.
    for ([_][]const []const u8{ &.{"\x1b"}, &.{"\x1b\x1b\x1b"}, &.{ "\x1b", "\x1b" }, &.{"x\x1b"} }) |reads| {
        typed = .{};
        for (reads) |bytes| try std.testing.expect(!stopRequested(&typed, bytes));
        try std.testing.expect(stopRequested(&typed, ""));
        try std.testing.expect(!stopRequested(&typed, ""));
    }
}

fn reportError(err: anyerror) void {
    switch (err) {
        // Explained where they were found.
        error.EngineUnusable,
        error.EnginesUnreadable,
        error.ExecUnavailable,
        error.InvalidManifest,
        error.ModelUnreadable,
        error.PlatformUnavailable,
        error.PolicyUnsupported,
        error.ProbeUnavailable,
        error.UnknownEngine,
        => {},
        else => tty.diag("zzzbench compare: {s}\n", .{@errorName(err)}),
    }
}

test "comparison headless output, live view and receipt agree on depth and invalid streams" {
    const engine_manifest = @import("engine_manifest.zig");
    const engine_registry = @import("engine_registry.zig");
    const exec_client = @import("exec_client.zig");
    const testing = std.testing;
    const Fixture = struct {
        const empty =
            \\{"n_prompt":0,"n_gen":32,"n_depth":0,"n_threads":4,"avg_ts":60}
        ;
        const deep =
            \\{"n_prompt":0,"n_gen":32,"n_depth":128,"n_threads":4,"avg_ts":40}
        ;
        const prompt =
            \\{"n_prompt":128,"n_gen":0,"n_depth":0,"n_threads":4,"avg_ts":64}
        ;
        const cached =
            \\{"n_prompt":128,"n_gen":0,"n_depth":128,"n_threads":4,"avg_ts":80}
        ;
        truncate: bool = false,

        fn send(ctx: *anyopaque, inv: run.Invocation, sink: exec_client.Sink) anyerror!exec_client.Outcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (inv.arm == 0) {
                const done: proto.EngineReport = .{
                    .phase = 2,
                    .ts_ns = std.time.ns_per_s,
                    .token_index = 32,
                    .tokens_total = 32,
                    .decode_tok_s = 32,
                    .prefill_tok_s = 128,
                };
                const bytes = std.mem.asBytes(&done);
                sink.write(sink.context, .stdout, bytes);
                if (self.truncate) sink.write(sink.context, .stdout, bytes[0..13]);
            } else {
                const rows = if (inv.round == 1)
                    "[" ++ empty ++ "," ++ deep ++ "," ++ prompt ++ "," ++ cached ++ "]"
                else
                    "[" ++ deep ++ "," ++ empty ++ "," ++ cached ++ "," ++ prompt ++ "]";
                sink.write(sink.context, .stdout, rows);
            }
            return .{ .kind = .exited, .reason = .none, .exit_code = 0 };
        }
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const ids = &.{ "zzz", "llamacpp", "llamacpp-depth" };
    var arms: [ids.len]plan_mod.ArmPlan = undefined;
    var diagnostic: engine_manifest.Diagnostic = .{};
    const manifests = try engine_registry.loadBuiltins(a, &diagnostic);
    const policy: plan_mod.Policy = .{ .n_prompt = 128, .n_generate = 32, .threads = 4, .reps = 2 };
    inline for (ids, &arms) |id, *arm| {
        arm.* = try prepare.planArm(a, testing.io, try prepare.findManifest(manifests, id, .android), .{
            .platform = .android,
            .model = "model.gguf",
            .threads = policy.threads,
            .n_prompt = policy.n_prompt,
            .n_generate = policy.n_generate,
            .workspace = "fixture",
        });
    }
    const plan: plan_mod.Plan = .{ .run_id = 1, .model_path = "model.gguf", .device = "test", .policy = policy, .arms = &arms };
    for ([_]bool{ false, true }) |truncate| {
        var receipt = try receipt_mod.Receipt.create(a, testing.io, root, if (truncate) "partial" else "valid", 1, ids);
        defer receipt.deinit();
        var live: live_mod.LiveComparison = .{ .io = testing.io, .receipt = &receipt };
        live.seed(plan);
        var fixture: Fixture = .{ .truncate = truncate };
        const result = try run.execute(testing.allocator, a, plan, .{ .context = &fixture, .execute = Fixture.send }, live.recorder());
        try receipt.writeResult(result);
        try testing.expect(receipt.complete());
        live.markDone(result);
        const view = live.snapshot();
        var headless: std.Io.Writer.Allocating = .init(a);
        try json.writeResult(&headless.writer, result);
        const saved = try std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fs.path.join(a, &.{ receipt.root, "result.json" }), a, .limited(65536));
        try testing.expectEqualStrings(headless.written(), saved);
        const summary = try std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fs.path.join(a, &.{ receipt.root, "SUMMARY.md" }), a, .limited(65536));
        var printed: std.Io.Writer.Allocating = .init(a);
        try table.write(&printed.writer, result);
        try testing.expectEqual(60, view.arms[1].metrics.get(.decode).tps.?);
        try testing.expectEqual(80, view.arms[2].metrics.get(.prefill).tps.?);
        try testing.expect(view.arms[1].metrics.get(.decode).ratio == null and view.arms[2].metrics.get(.prefill).ratio == null);
        for (result.arms[2].repetitions) |rep| try testing.expectEqual(40, rep.sample.decode_tps.?);
        if (truncate) {
            try testing.expect(!result.arms[0].complete and view.arms[0].metrics.get(.decode).tps == null);
            try testing.expect(view.arms[0].cells[1] == .failed and view.arms[2].metrics.get(.decode).ratio == null);
            try testing.expect(std.mem.indexOf(u8, saved, "\"complete\": false") != null);
            try testing.expect(std.mem.indexOf(u8, summary, "no_result") != null);
            try testing.expect(std.mem.indexOf(u8, printed.written(), "1.25x") == null);
        } else {
            try testing.expectEqual(0.5, view.arms[1].metrics.get(.prefill).ratio.?);
            try testing.expectEqual(1.25, view.arms[2].metrics.get(.decode).ratio.?);
            try testing.expect(std.mem.indexOf(u8, saved, "\"decode_ratio\": 1.25") != null);
            try testing.expect(std.mem.indexOf(u8, summary, "1.250×") != null);
            try testing.expect(std.mem.indexOf(u8, printed.written(), "different starting depth") != null);
        }
    }
}

/// Plays the probe for one comparison of zzz with llamacpp by the built
/// executable. Between the plan and the first engine's answer it does what a
/// disk or a terminal may do to the command meanwhile.
const StandInProbe = struct {
    const net = @import("net_compat");
    const FakeProbe = @import("exec_client.zig").FakeProbe;

    listener: net.fd_t,
    /// Where receipts are made. One found there is spoiled.
    runs: ?std.Io.Dir = null,
    /// The end the command's stdout is read from, to be closed.
    stdout: ?std.Io.File = null,
    /// The end its stderr is read from. What is in it by then goes to `said`.
    stderr: ?std.Io.File = null,
    said_buf: [512]u8 = undefined,
    said: []const u8 = "",
    /// The first engine never answers.
    stalls: bool = false,
    /// The programs that exit with 1 and no output.
    failing: []const []const u8 = &.{},
    /// On a Linux device whose conditions are judged, the frames it sends
    /// around each engine's run, which takes no time. On an Android one, null,
    /// it sends none.
    reports: ?enum { before, before_and_after } = null,
    failure: ?anyerror = null,

    fn listen(path: []const u8) !net.fd_t {
        const address: net.Address = try .initUnix(path);
        const fd = try net.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
        errdefer net.close(fd);
        try net.bind(fd, address.ptr(), address.len());
        try net.listen(fd, 1);
        return fd;
    }

    fn work(self: *StandInProbe) void {
        self.serve() catch |err| {
            self.failure = err;
        };
    }

    fn serve(self: *StandInProbe) !void {
        var pending = [_]std.posix.pollfd{.{ .fd = self.listener, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&pending, 10_000) == 0) return error.NobodyConnected;
        const fd = try net.accept(self.listener, null, null, 0);
        defer net.close(fd);
        var probe: FakeProbe = .{ .fd = fd, .client = undefined };
        var hello: proto.Hello = .{ .capabilities = proto.capability_exec, .platform = proto.platform_android };
        if (self.reports != null) {
            hello.capabilities |= proto.capability_device_conditions;
            hello.platform = proto.platform_linux;
        }
        @memcpy(hello.device_name[0.."test-device".len], "test-device");
        @memcpy(hello.source[0.."linux sysfs".len], "linux sysfs");
        try probe.sendBytes(std.mem.asBytes(&hello));

        var running = false;
        while (true) {
            var request: proto.ExecRequest.Decoded = undefined;
            probe.readRequest(&request) catch |err| switch (err) {
                // Whatever is left over was no request.
                error.ClientGone => return if (probe.pos == 0) {} else error.Desync,
                else => return err,
            };
            const command = std.fs.path.basename(request.argv()[0]);
            const answer = if (std.mem.eql(u8, command, "sha256sum"))
                ""
            else if (std.mem.eql(u8, command, "llama-bench"))
                \\[{"n_prompt":16,"n_gen":0,"n_depth":0,"n_threads":4,"avg_ts":64},
                \\{"n_prompt":0,"n_gen":32,"n_depth":0,"n_threads":4,"avg_ts":60}]
            else
                std.mem.asBytes(&proto.EngineReport{
                    .phase = 2,
                    .ts_ns = std.time.ns_per_s,
                    .token_index = 32,
                    .tokens_total = 32,
                    .decode_tok_s = 32,
                    .prefill_tok_s = 128,
                });
            if (answer.len > 0 and !running) {
                try self.interfere();
                running = true;
            }
            const reports = if (answer.len > 0) self.reports else null;
            if (reports != null) try probe.sendTelemetry(.{});
            try probe.sendEvent(.{ .kind = .accepted, .run_id = request.run_id });
            if (self.stalls and answer.len > 0) continue;
            const fails = for (self.failing) |program| {
                if (std.mem.eql(u8, command, program)) break true;
            } else false;
            if (!fails) try probe.sendOutput(request.run_id, 0, .stdout, answer);
            if (reports == .before_and_after) try probe.sendTelemetry(.{});
            try probe.sendEvent(.{ .kind = .exited, .run_id = request.run_id, .exit_code = @intFromBool(fails) });
        }
    }

    fn interfere(self: *StandInProbe) !void {
        const io = std.testing.io;
        if (self.runs) |runs| try spoilReceipt(runs);
        if (self.stdout) |file| file.close(io);
        if (self.stderr) |file| {
            var pending = [_]std.posix.pollfd{.{ .fd = file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&pending, 0) > 0) self.said = self.said_buf[0..try file.readStreaming(io, &.{&self.said_buf})];
        }
    }

    /// Puts a file where one engine's output goes, and a directory where the
    /// result goes.
    fn spoilReceipt(runs: std.Io.Dir) !void {
        const io = std.testing.io;
        var entries = runs.iterate();
        const receipt = try entries.next(io) orelse return error.NoReceipt;
        var dir = try runs.openDir(io, receipt.name, .{});
        defer dir.close(io);
        try dir.access(io, "plan.json", .{});
        try dir.writeFile(io, .{ .sub_path = "llamacpp", .data = "" });
        try dir.createDir(io, "result.json", .default_dir);
    }
};

/// One comparison by the built executable, through either front end, with a
/// directory for its probe's socket and its receipts.
const BuiltComparison = struct {
    const process = @import("process.zig");
    const io = std.testing.io;
    const FrontEnd = enum { headless, screen };

    tmp: std.testing.TmpDir,
    /// `ZZZBENCH_RUNS_DIR`, open.
    runs: std.Io.Dir,
    runs_path: []const u8,
    argv: []const []const u8,
    env: std.process.Environ.Map,
    probe: StandInProbe,

    /// `arena` must outlive what is returned.
    fn init(arena: std.mem.Allocator, front_end: FrontEnd) !BuiltComparison {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var runs = try tmp.dir.createDirPathOpen(io, "runs", .{ .open_options = .{ .iterate = true } });
        errdefer runs.close(io);
        // Relative, so that the socket's fits an address wherever the checkout is.
        const runs_path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/runs", .{tmp.sub_path});
        const socket = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/probe.sock", .{tmp.sub_path});
        var env: std.process.Environ.Map = .init(arena);
        try env.put("PATH", "/no-such-zzzbench-test-path");
        try env.put("ZZZBENCH_RUNS_DIR", runs_path);
        const command: []const []const u8 = if (front_end == .headless) &.{"compare"} else &.{};
        return .{
            .tmp = tmp,
            .runs = runs,
            .runs_path = runs_path,
            .argv = try std.mem.concat(arena, []const u8, &.{
                &.{@import("test_options").zzzbench_exe},
                command,
                &.{ socket, "--vs", "llamacpp", "--model", "/data/local/tmp/model.gguf", "--reps", "1" },
            }),
            .env = env,
            .probe = .{ .listener = try StandInProbe.listen(socket) },
        };
    }

    fn deinit(self: *BuiltComparison) void {
        StandInProbe.net.close(self.probe.listener);
        self.runs.close(io);
        self.tmp.cleanup();
    }

    /// Gives both engines a path of their own on a Linux device, where the
    /// built-in ones are found only over SSH.
    fn placeEngines(self: *BuiltComparison, arena: std.mem.Allocator) !void {
        try self.tmp.dir.createDir(io, "engines", .default_dir);
        const manifests = [_][2][]const u8{
            .{ "engines/zzz.toml", @embedFile("engines/zzz.toml") },
            .{ "engines/llamacpp.toml", @embedFile("engines/llamacpp.toml") },
        };
        for (manifests) |manifest| {
            const text = try std.mem.replaceOwned(u8, arena, manifest[1], "{workspace}", "/opt/bench");
            try self.tmp.dir.writeFile(io, .{ .sub_path = manifest[0], .data = text });
        }
        self.argv = try std.mem.concat(arena, []const u8, &.{
            self.argv,
            &.{ "--engine-dir", try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/engines", .{self.tmp.sub_path}) },
        });
    }

    /// The path of the only receipt.
    fn receiptPath(self: *BuiltComparison, arena: std.mem.Allocator) ![]const u8 {
        var entries = self.runs.iterate();
        const receipt = try entries.next(io) orelse return error.NoReceipt;
        return std.fmt.allocPrint(arena, "{s}/{s}", .{ self.runs_path, receipt.name });
    }

    /// Runs it with the reading ends of its streams given to the probe, stdout
    /// only if that is to close it. Returns its exit status and adds to `said`
    /// all of its stderr.
    fn run(self: *BuiltComparison, close_stdout: bool, said: *std.Io.Writer.Allocating) !u8 {
        var child = try process.spawn(io, .{
            .argv = self.argv,
            .environ_map = &self.env,
            .stdin = .ignore,
            .stdout = if (close_stdout) .pipe else .ignore,
            .stderr = .pipe,
        });
        defer process.cleanup(&child, io);
        self.probe.stdout = child.stdout;
        self.probe.stderr = child.stderr;
        // The probe closes it.
        child.stdout = null;
        const thread = try std.Thread.spawn(.{}, StandInProbe.work, .{&self.probe});
        const ended = process.wait(&child, io, .within(10 * std.time.ns_per_s));
        // The probe serves it for as long as it is there.
        if (ended) |_| {} else |_| process.cleanup(&child, io);
        thread.join();
        const term = try ended;
        try std.testing.expectEqual(null, self.probe.failure);
        try said.writer.writeAll(self.probe.said);
        var buf: [512]u8 = undefined;
        while (child.stderr.?.readStreaming(io, &.{&buf})) |n| {
            try said.writer.writeAll(buf[0..n]);
        } else |err| if (err != error.EndOfStream) return err;
        return term.exited;
    }
};

test "both front ends print the numbers, then the same lines on what the receipt lacks" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (std.enums.values(BuiltComparison.FrontEnd)) |front_end| {
        errdefer std.debug.print("with the {t} front end\n", .{front_end});
        var comparison: BuiltComparison = try .init(arena, front_end);
        defer comparison.deinit();
        comparison.probe.runs = comparison.runs;
        const thread = try std.Thread.spawn(.{}, StandInProbe.work, .{&comparison.probe});
        const output = BuiltComparison.process.capture(testing.allocator, testing.io, comparison.argv, 10_000, &comparison.env);
        thread.join();
        const result = try output;
        defer result.deinit(testing.allocator);
        errdefer std.debug.print("{any}\n{s}\n", .{ result.term, result.stderr });

        try testing.expectEqual(null, comparison.probe.failure);
        try testing.expectEqual(0, result.term.exited);
        const root = try comparison.receiptPath(arena);
        const numbers = try std.fmt.allocPrint(arena,
            \\zzz                     128.00           32.00   1.00x pf / 1.00x dec
            \\  prefill: 1 measured, range 128.00–128.00 tok/s; spread unknown (one repetition)
            \\  decode: 1 measured, range 32.00–32.00 tok/s; spread unknown (one repetition)
            \\llama.cpp                64.00           60.00   0.50x pf / —      dec
            \\  decode ratio withheld (different starting depth)
            \\  prefill: 1 measured, range 64.00–64.00 tok/s; spread unknown (one repetition)
            \\  decode: 1 measured, range 60.00–60.00 tok/s; spread unknown (one repetition)
            \\
            \\receipt  {s}
            \\
        , .{root});
        try testing.expect(std.mem.indexOf(u8, result.stdout, numbers) != null);
        // The screen is left once, and before the numbers go where it was.
        const screens: usize = @intFromBool(front_end == .screen);
        try testing.expectEqual(screens, std.mem.count(u8, result.stdout, "\x1b[?1049h"));
        try testing.expectEqual(screens, std.mem.count(u8, result.stdout, "\x1b[?1049l"));
        try testing.expectEqualStrings(try std.fmt.allocPrint(arena, spoiled, .{root}), result.stderr);
        const summary = try std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fs.path.join(arena, &.{ root, "SUMMARY.md" }), arena, .limited(65536));
        try testing.expect(std.mem.indexOf(u8, summary, "digests: [plan.json](plan.json). ") != null);
        try testing.expect(std.mem.indexOf(u8, summary, "conditions: not saved. Raw process output was not all saved.\n") != null);
    }
}

/// What stderr says of a receipt `StandInProbe` spoiled.
const spoiled =
    \\zzzbench compare: could not write all of the engines' output: NotDir
    \\zzzbench compare: could not write {0s}/result.json: IsDir
    \\zzzbench compare: receipt at {0s} is incomplete
    \\
;

test "both front ends say what the receipt lacks when stdout has gone away" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (std.enums.values(BuiltComparison.FrontEnd)) |front_end| {
        errdefer std.debug.print("with the {t} front end\n", .{front_end});
        var comparison: BuiltComparison = try .init(arena, front_end);
        defer comparison.deinit();
        comparison.probe.runs = comparison.runs;
        var said: std.Io.Writer.Allocating = .init(arena);
        try testing.expectEqual(@intFromEnum(cli.ExitStatus.setup), try comparison.run(true, &said));
        const root = try comparison.receiptPath(arena);
        try testing.expectEqualStrings(try std.fmt.allocPrint(arena, spoiled ++ "zzzbench compare: WriteFailed\n", .{root}), said.written());
    }
}

test "a probe is sent requests and nothing else when a comparison starts without one of its streams" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { closing: []const u8, prints: bool };

    for ([_]View{ .screen, .table, .json }) |view| {
        for ([_]Case{
            .{ .closing = "0<&-", .prints = true },
            .{ .closing = "1>&-", .prints = false },
            .{ .closing = "2>&-", .prints = true },
            .{ .closing = "0<&- 1>&- 2>&-", .prints = false },
        }) |case| {
            errdefer std.debug.print("with {s} and the {t} view\n", .{ case.closing, view });
            var comparison: BuiltComparison = try .init(arena, if (view == .screen) .screen else .headless);
            defer comparison.deinit();
            // So that there is something to say on stderr too.
            comparison.probe.runs = comparison.runs;
            const thread = try std.Thread.spawn(.{}, StandInProbe.work, .{&comparison.probe});
            const output = BuiltComparison.process.capture(testing.allocator, testing.io, try std.mem.concat(arena, []const u8, &.{
                &.{ "/bin/sh", "-c", try std.fmt.allocPrint(arena, "exec \"$0\" \"$@\" {s}", .{case.closing}) },
                comparison.argv,
                if (view == .json) &.{"--json"} else &.{},
            }), 10_000, &comparison.env);
            thread.join();
            const result = try output;
            defer result.deinit(testing.allocator);
            errdefer std.debug.print("{any}\n{s}\n{s}\n", .{ result.term, result.stdout, result.stderr });

            try testing.expectEqual(null, comparison.probe.failure);
            try testing.expectEqual(@intFromEnum(@as(cli.ExitStatus, if (case.prints) .success else .setup)), result.term.exited);
            try testing.expectEqual(case.prints, result.stdout.len > 0);
        }
    }
}

test "a run on a Linux device counts however short it is, but not if its probe reported nothing while it ran" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const reason = "device state unknown: the probe sent no telemetry while it ran";

    for ([_]bool{ true, false }) |reported| {
        errdefer std.debug.print("with a report {s}\n", .{if (reported) "at the end" else "only from before"});
        var comparison: BuiltComparison = try .init(arena, .headless);
        defer comparison.deinit();
        try comparison.placeEngines(arena);
        comparison.probe.reports = if (reported) .before_and_after else .before;
        const thread = try std.Thread.spawn(.{}, StandInProbe.work, .{&comparison.probe});
        const output = BuiltComparison.process.capture(testing.allocator, testing.io, comparison.argv, 10_000, &comparison.env);
        thread.join();
        const result = try output;
        defer result.deinit(testing.allocator);
        errdefer std.debug.print("{any}\n{s}\n{s}\n", .{ result.term, result.stdout, result.stderr });

        try testing.expectEqual(null, comparison.probe.failure);
        // Both engines, in the table and in both files of the receipt.
        const root = try comparison.receiptPath(arena);
        var files: [2][]const u8 = undefined;
        for (&files, [_][]const u8{ "result.json", "SUMMARY.md" }) |*text, name| {
            text.* = try std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fs.path.join(arena, &.{ root, name }), arena, .limited(65536));
        }
        for ([_][]const u8{ result.stdout, files[0], files[1] }) |text| {
            try testing.expectEqual(@as(usize, if (reported) 0 else 4), std.mem.count(u8, text, reason));
        }
        try testing.expectEqual(reported, std.mem.indexOf(u8, result.stdout, "zzz                     128.00           32.00 ") != null);
    }
}

test "a comparison exits with 1 when no engine has a result, and with 0 when one does" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { failing: []const []const u8, status: cli.ExitStatus };

    for (std.enums.values(BuiltComparison.FrontEnd)) |front_end| {
        for ([_]Case{
            .{ .failing = &.{ "zzz", "llama-bench" }, .status = .failed },
            .{ .failing = &.{"zzz"}, .status = .success },
            .{ .failing = &.{"llama-bench"}, .status = .success },
        }) |case| {
            errdefer std.debug.print("with the {t} front end, expecting {t}\n", .{ front_end, case.status });
            var comparison: BuiltComparison = try .init(arena, front_end);
            defer comparison.deinit();
            comparison.probe.failing = case.failing;
            const thread = try std.Thread.spawn(.{}, StandInProbe.work, .{&comparison.probe});
            const output = BuiltComparison.process.capture(testing.allocator, testing.io, comparison.argv, 10_000, &comparison.env);
            thread.join();
            const result = try output;
            defer result.deinit(testing.allocator);
            errdefer std.debug.print("{any}\n{s}\n{s}\n", .{ result.term, result.stdout, result.stderr });

            try testing.expectEqual(null, comparison.probe.failure);
            // Either way there is a table, a whole receipt and nothing on stderr.
            const receipt = try std.fmt.allocPrint(arena, "\nreceipt  {s}\n", .{try comparison.receiptPath(arena)});
            try testing.expect(std.mem.endsWith(u8, result.stdout, receipt));
            try testing.expectEqual(2 * case.failing.len, std.mem.count(u8, result.stdout, "nonzero_exit"));
            try testing.expectEqualStrings("", result.stderr);
            try testing.expectEqual(@intFromEnum(case.status), result.term.exited);
        }
    }
}

test "a comparison that cannot start for want of a current directory exits with 2" {
    const testing = std.testing;
    const process = @import("process.zig");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, @import("test_options").zzzbench_exe, arena);
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    for ([_][]const []const u8{ &.{"compare"}, &.{} }) |command| {
        const result = try process.capture(arena, testing.io, try std.mem.concat(arena, []const u8, &.{
            &.{ "/bin/sh", "-c", "mkdir \"$1\" && cd \"$1\" && rmdir \"$1\" && shift && exec \"$@\"", "sh" },
            &.{ try std.fs.path.join(arena, &.{ root, "gone" }), exe },
            command,
            &.{ "./probe.sock", "--vs", "llamacpp", "--model", "/m.gguf" },
        }), 10_000, null);
        errdefer std.debug.print("{any}\n{s}\n{s}\n", .{ result.term, result.stdout, result.stderr });
        try testing.expectEqual(@intFromEnum(cli.ExitStatus.setup), result.term.exited);
        try testing.expectEqualStrings("", result.stdout);
        try testing.expectStringStartsWith(result.stderr, "zzzbench compare: cannot tell the current directory: ");
    }
}

test "a signal ends a live comparison once the terminal is as it was" {
    const Terminal = @import("stand_in.zig").Terminal;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var comparison: BuiltComparison = try .init(arena_state.allocator(), .screen);
    defer comparison.deinit();
    comparison.probe.stalls = true;
    var terminal: Terminal = try .init();
    defer terminal.deinit();
    const thread = try std.Thread.spawn(.{}, StandInProbe.work, .{&comparison.probe});
    // After the bench has gone, and its connection with it.
    defer thread.join();
    var child = try terminal.start(comparison.argv, &comparison.env, .terminal);
    defer BuiltComparison.process.cleanup(&child, BuiltComparison.io);
    try terminal.waitFor(Terminal.frame_end);
    try std.posix.kill(child.id.?, .TERM);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .TERM }, try terminal.finish(&child));
    _ = try terminal.expectLeft(1);
}

test "a finished comparison is laid out again when its terminal changes size, and any key leaves it" {
    const Terminal = @import("stand_in.zig").Terminal;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var comparison: BuiltComparison = try .init(arena_state.allocator(), .screen);
    defer comparison.deinit();
    var terminal: Terminal = try .init();
    defer terminal.deinit();
    const thread = try std.Thread.spawn(.{}, StandInProbe.work, .{&comparison.probe});
    // After the bench has gone, and its connection with it.
    defer thread.join();
    var child = try terminal.start(comparison.argv, &comparison.env, .terminal);
    defer BuiltComparison.process.cleanup(&child, BuiltComparison.io);
    // What its last row says, in a frame for each size.
    for ([_]u16{ 100, 60, 30 }) |cols| {
        if (cols < 100) try terminal.resize(cols, 40);
        try terminal.waitFor("any key");
        terminal.drawn.clearRetainingCapacity();
    }
    try terminal.press(" ");
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try terminal.finish(&child));
}

test "a terminal that takes no output does not keep a finished comparison from ending" {
    const Terminal = @import("stand_in.zig").Terminal;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var comparison: BuiltComparison = try .init(arena_state.allocator(), .screen);
    defer comparison.deinit();
    var terminal: Terminal = try .init();
    defer terminal.deinit();
    const thread = try std.Thread.spawn(.{}, StandInProbe.work, .{&comparison.probe});
    // After the bench has gone, and its connection with it.
    defer thread.join();
    var child = try terminal.start(comparison.argv, &comparison.env, .terminal);
    defer BuiltComparison.process.cleanup(&child, BuiltComparison.io);
    try terminal.waitFor("any key");
    try terminal.hold();
    try terminal.press(" ");
    try terminal.waitForFirstMode();
    try std.posix.kill(child.id.?, .HUP);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .HUP }, try terminal.finish(&child));
}

test "a receipt that cannot be made is reported before the first run, and again beside the numbers" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (std.enums.values(BuiltComparison.FrontEnd)) |front_end| {
        errdefer std.debug.print("with the {t} front end\n", .{front_end});
        var comparison: BuiltComparison = try .init(arena, front_end);
        defer comparison.deinit();
        try comparison.runs.writeFile(testing.io, .{ .sub_path = "file", .data = "" });
        const file = try std.fmt.allocPrint(arena, "{s}/file", .{comparison.runs_path});
        try comparison.env.put("ZZZBENCH_RUNS_DIR", file);

        var said: std.Io.Writer.Allocating = .init(arena);
        try testing.expectEqual(0, try comparison.run(false, &said));
        const early = comparison.probe.said;
        try testing.expectStringStartsWith(early, try std.fmt.allocPrint(arena, "zzzbench compare: could not create {s}/", .{file}));
        try testing.expectStringEndsWith(early, ": NotDir\nzzzbench compare: this comparison has no receipt\n");
        try testing.expectEqual(2, std.mem.count(u8, early, "\n"));
        try testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ early, early }), said.written());
    }
}

test "numbers that cannot be printed fail the comparison, and what its receipt lacks is still said" {
    const Stderr = @import("stand_in.zig").Stderr;
    const fixture = @import("comparison/fixture.zig");
    const io = @import("failing_io.zig").write(error.BrokenPipe);
    var receipt: receipt_mod.Receipt = .{ .gpa = std.testing.allocator, .io = std.testing.io, .root = "runs/example", .engine_ids = &.{} };
    receipt.lost.set(.directory, error.AccessDenied);
    inline for (.{ .table, .json }) |format| {
        var stderr: Stderr = try .begin();
        defer stderr.deinit();
        try std.testing.expectError(error.WriteFailed, printResult(io, fixture.result, receipt, format));
        try std.testing.expect(std.mem.indexOf(u8, try stderr.take(), "runs/example: AccessDenied\n") != null);
    }
}

/// What stderr says of a `compare` with `args` that ends before its first run,
/// on a probe that says it runs on `platform` (`proto.platform_*`). Exit 2.
fn refusal(arena: std.mem.Allocator, platform: u8, args: []const []const u8) ![]const u8 {
    const process = @import("process.zig");
    const stand_in = @import("stand_in.zig");
    const hello: proto.Hello = .{ .capabilities = proto.capability_exec, .platform = platform };
    var probe: stand_in.Probe = try .init();
    defer probe.deinit();
    probe.greeting = std.mem.asBytes(&hello);
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/no-such-zzzbench-test-path");
    const thread = try std.Thread.spawn(.{}, stand_in.Probe.serve, .{&probe});
    const ended = process.capture(arena, std.testing.io, try std.mem.concat(arena, []const u8, &.{
        &.{ @import("test_options").zzzbench_exe, "compare", probe.endpoint, "--vs", "llamacpp" }, args,
    }), 10_000, &env);
    thread.join();
    const result = try ended;
    try std.testing.expectEqual(null, probe.failure);
    try std.testing.expectEqual(@intFromEnum(cli.ExitStatus.setup), result.term.exited);
    try std.testing.expectEqualStrings("", result.stdout);
    return result.stderr;
}

test "an engine that cannot be used is named with the options that choose it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // On this computer the model only has to exist.
    const model = @import("test_options").zzzbench_exe;
    try std.testing.expectEqualStrings(
        "zzzbench compare: engine '/no-such?[2J/zzz' cannot be used: FileNotFound; check --engine-bin or ZZZBENCH_ENGINE_BIN\n",
        try refusal(arena, proto.platform_darwin, &.{ "--model", model, "--engine-bin", "/no-such\x1b[2J/zzz" }),
    );
    // There, but nothing that runs.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "zzz", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "zzz", arena);
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "zzzbench compare: engine '{s}' cannot be used: AccessDenied; check --engine-bin or ZZZBENCH_ENGINE_BIN\n", .{path}),
        try refusal(arena, proto.platform_darwin, &.{ "--model", model, "--engine-bin", path }),
    );
}

test "a policy an engine cannot run is reported once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings(
        "zzzbench compare: engine 'llamacpp' cannot run this policy: UnsupportedPrompt\n",
        try refusal(arena_state.allocator(), proto.platform_android, &.{ "--model", "/data/local/tmp/model.gguf", "--prompt", "Hello" }),
    );
}

test "no diagnostic of a comparison prints an argument the terminal would act on" {
    const process = @import("process.zig");
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", "/no-such-zzzbench-test-path");
    const hostile = "/no-such\x1b[2J.sock";
    for ([_]struct { args: []const []const u8, expected: []const u8 }{
        .{ .args = &.{hostile}, .expected = "no probe at /no-such?[2J.sock" },
        .{ .args = &.{ "/no-such.sock", "--probe", "other:" ++ hostile }, .expected = "(zzzbench compare /no-such?[2J.sock ...)" },
    }) |case| {
        const argv = try std.mem.concat(gpa, []const u8, &.{
            &.{ @import("test_options").zzzbench_exe, "compare" },
            case.args,
            &.{ "--vs", "llamacpp", "--model", "/tmp/model.gguf" },
        });
        defer gpa.free(argv);
        const result = try process.capture(gpa, std.testing.io, argv, 10_000, &env);
        defer result.deinit(gpa);
        errdefer std.debug.print("{any}\n{f}\n", .{ result.term, tty.safe(result.stderr) });
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, case.expected) != null);
        try std.testing.expectEqual(null, std.mem.indexOfScalar(u8, result.stderr, 0x1b));
    }
}
