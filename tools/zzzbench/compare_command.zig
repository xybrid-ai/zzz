//! Comparison commands: the headless `compare` and the dashboard's `--vs`.
//!
//! Both resolve adapters, plan the arms, run the coordinator over a probe
//! connection, and write the same receipt; they differ only in what they
//! draw while the run happens.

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
const run = @import("comparison/run.zig");
const table = @import("comparison/table.zig");
const Peer = @import("peer.zig").Peer;
const tty = @import("tty.zig");
const comparison_screen = @import("ui/comparison_screen.zig");

pub const reportEngineRegistryError = prepare.reportEngineRegistryError;

/// The headless half of `--vs`: resolve manifests, run the comparison on
/// one probe, and print the same `result.json` the receipt holds.
///
/// The probe must already be running with `--allow-exec`. Bootstrapping
/// one on demand belongs with the dashboard path that knows how to push
/// binaries; refusing early with the exact restart instruction beats
/// silently measuring nothing.
pub fn runComparison(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    workspace_path: []const u8,
    opts: cli.Options,
    peers: []const Peer,
) !void {
    var prepared = try prepare.prepareComparison(gpa, arena, io, environ, workspace_path, opts, peers);
    defer prepared.deinit();
    var receipt = try prepared.startReceipt(gpa, io);
    defer receipt.deinit();

    var transport = prepared.transport();
    transport.busy_notice = ProbeTransport.waitingNotice(&prepared.plan.device);
    const result = try run.execute(gpa, arena, prepared.plan, transport.transport(), receipt.recorder());
    try receipt.writeResult(result);
    try printResult(io, result, receipt, if (opts.json) .json else .table);
}

/// The dashboard's `--vs`: the same plan, transport and receipt the
/// headless path uses, with the run drawn while it happens.
///
/// The probe serves one client at a time, so a comparison cannot share
/// the socket with a live telemetry dashboard. Rather than pretend
/// otherwise, `--vs` is its own screen for the duration of the run: the
/// comparison owns the connection, and the device conditions the
/// dashboard would have shown are recorded per repetition in the
/// receipt instead.
pub fn runComparisonScreen(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    workspace_path: []const u8,
    opts: cli.Options,
    peers: []const Peer,
) !void {
    var prepared = try prepare.prepareComparison(gpa, arena, io, environ, workspace_path, opts, peers);
    defer prepared.deinit();
    var receipt = try prepared.startReceipt(gpa, io);
    defer receipt.deinit();

    var live: live_mod.LiveComparison = .{ .io = io, .receipt = &receipt };
    live.seed(prepared.plan);

    var raw_tty = tui.RawTty.enable();
    defer raw_tty.disable();
    try tty.write(tui.terminal.enter_alt_screen);
    defer tty.write(tui.terminal.leave_alt_screen) catch {};
    if (raw_tty.enabled) tui.terminal.drainStdin();

    var worker: live_mod.Worker = .{
        .gpa = gpa,
        .arena = arena,
        .plan = prepared.plan,
        .transport = prepared.transport(),
        .live = &live,
    };
    const thread = try std.Thread.spawn(.{}, live_mod.Worker.work, .{&worker});
    // Declared after the receipt and the socket, so LIFO unwinding ends
    // the worker *before* the state it is still using goes away. Every
    // exit from here — including an error unwinding out of a render —
    // has to wait for it, and asks it to stop first so waiting is
    // bounded by one repetition rather than by the whole run.
    var joined = false;
    defer if (!joined) {
        live.requestStop();
        thread.join();
    };

    // The run happens on the worker; this loop only draws it and reads
    // keys, so a slow terminal can never stall a measurement. A frame
    // that cannot be drawn is dropped rather than propagated: losing the
    // display is not a reason to abandon a measurement in flight.
    while (true) {
        comparison_screen.render(live.snapshot()) catch {};
        if (live.runEnded()) break;
        if (raw_tty.enabled and readStopKey()) live.requestStop();
        std.Io.sleep(io, .fromMilliseconds(100), .awake) catch {};
    }
    thread.join();
    joined = true;

    if (worker.failure) |err| return err;
    const result = worker.result.?;
    try receipt.writeResult(result);

    live.markDone(result);
    comparison_screen.render(live.snapshot()) catch {};
    if (raw_tty.enabled) waitForKey();

    // The table also goes to the real terminal, so a comparison run
    // through the dashboard leaves the same artifact a scripted one
    // does rather than vanishing with the alternate screen.
    try tty.write(tui.terminal.leave_alt_screen);
    raw_tty.disable();
    try printResult(io, result, receipt, .table);
}

/// The numbers on stdout, then on stderr what could not be saved of them: a
/// comparison that lost its receipt is still one that was measured.
fn printResult(io: std.Io, result: result_mod.Result, receipt: receipt_mod.Receipt, format: enum { table, json }) !void {
    // Also when stdout takes no more, as in `zzzbench compare | head`.
    defer std.debug.print("{f}", .{std.fmt.alt(receipt, .writeLost)});
    var stdout_buffer: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    switch (format) {
        .json => try json.writeResult(&stdout.interface, result),
        .table => {
            try table.write(&stdout.interface, result);
            if (receipt.dir != null) try stdout.interface.print("\nreceipt  {f}\n", .{tty.safe(receipt.root)});
        },
    }
    try stdout.interface.flush();
}

fn readStopKey() bool {
    var buf: [8]u8 = undefined;
    const n = std.posix.read(std.posix.STDIN_FILENO, &buf) catch return false;
    for (buf[0..n]) |byte| {
        if (byte == 'q' or byte == 'Q' or byte == 0x1b or byte == 0x03) return true;
    }
    return false;
}

fn waitForKey() void {
    var pfd = [_]std.posix.pollfd{.{
        .fd = std.posix.STDIN_FILENO,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    // Bounded: a comparison left running on a desk should not hold the
    // alternate screen forever.
    const ready = std.posix.poll(&pfd, 120_000) catch return;
    if (ready == 0) return;
    var buf: [8]u8 = undefined;
    _ = std.posix.read(std.posix.STDIN_FILENO, &buf) catch {};
}

pub fn reportComparisonError(err: anyerror) void {
    switch (err) {
        // Already explained at the point it was detected.
        error.InvalidManifest,
        error.ProbeUnavailable,
        error.ExecUnavailable,
        error.UnknownEngine,
        error.PlatformUnavailable,
        error.MultiDeviceCompare,
        error.ModelUnreadable,
        => {},
        error.ModelRequired => std.debug.print(
            "zzzbench compare: --model PATH is required (the path on the device)\n",
            .{},
        ),
        error.NoComparators => std.debug.print(
            "zzzbench compare: --vs ID is required, e.g. --vs llamacpp\n",
            .{},
        ),
        else => std.debug.print("zzzbench compare: {s}\n", .{@errorName(err)}),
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
/// executable, and spoils the receipt between its plan and its first run.
const StandInProbe = struct {
    const net = @import("net_compat");
    const FakeProbe = @import("exec_client.zig").FakeProbe;

    listener: net.fd_t,
    /// Where receipts are made.
    runs: std.Io.Dir,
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
        @memcpy(hello.device_name[0.."test-device".len], "test-device");
        @memcpy(hello.source[0.."linux sysfs".len], "linux sysfs");
        try probe.sendBytes(std.mem.asBytes(&hello));

        var spoiled = false;
        while (true) {
            var request: proto.ExecRequest.Decoded = undefined;
            probe.readRequest(&request) catch |err| switch (err) {
                error.ClientGone => return,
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
            if (answer.len > 0 and !spoiled) {
                try self.spoilReceipt();
                spoiled = true;
            }
            try probe.sendEvent(.{ .kind = .accepted, .run_id = request.run_id });
            try probe.sendOutput(request.run_id, 0, .stdout, answer);
            try probe.sendEvent(.{ .kind = .exited, .run_id = request.run_id });
        }
    }

    /// Puts a file where one engine's output goes, and a directory where the
    /// result goes.
    fn spoilReceipt(self: *StandInProbe) !void {
        const io = std.testing.io;
        var entries = self.runs.iterate();
        const receipt = try entries.next(io) orelse return error.NoReceipt;
        var dir = try self.runs.openDir(io, receipt.name, .{});
        defer dir.close(io);
        try dir.access(io, "plan.json", .{});
        try dir.writeFile(io, .{ .sub_path = "llamacpp", .data = "" });
        try dir.createDir(io, "result.json", .default_dir);
    }
};

test "both front ends print the numbers, then the same lines on what the receipt lacks" {
    const process = @import("process.zig");
    const testing = std.testing;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_]struct { name: []const u8, args: []const []const u8 }{
        .{ .name = "headless", .args = &.{"compare"} },
        .{ .name = "screen", .args = &.{} },
    }) |front_end| {
        errdefer std.debug.print("with the {s} front end\n", .{front_end.name});
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var runs = try tmp.dir.createDirPathOpen(io, "runs", .{ .open_options = .{ .iterate = true } });
        defer runs.close(io);
        const base = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        const socket = try std.fmt.allocPrint(arena, "{s}/probe.sock", .{base});
        const runs_path = try std.fmt.allocPrint(arena, "{s}/runs", .{base});
        var env: std.process.Environ.Map = .init(arena);
        try env.put("PATH", "/no-such-zzzbench-test-path");
        try env.put("ZZZBENCH_RUNS_DIR", runs_path);

        const argv = try std.mem.concat(arena, []const u8, &.{
            &.{@import("test_options").zzzbench_exe},
            front_end.args,
            &.{ socket, "--vs", "llamacpp", "--model", "/data/local/tmp/model.gguf", "--reps", "1" },
        });

        var probe: StandInProbe = .{ .listener = try StandInProbe.listen(socket), .runs = runs };
        defer StandInProbe.net.close(probe.listener);
        const thread = try std.Thread.spawn(.{}, StandInProbe.work, .{&probe});
        const output = process.capture(testing.allocator, io, argv, 10_000, &env);
        thread.join();
        const result = try output;
        defer result.deinit(testing.allocator);
        errdefer std.debug.print("{any}\n{s}\n", .{ result.term, result.stderr });

        try testing.expectEqual(null, probe.failure);
        try testing.expectEqual(0, result.term.exited);
        var entries = runs.iterate();
        const receipt = (try entries.next(io)).?.name;
        const root = try std.fmt.allocPrint(arena, "{s}/{s}", .{ runs_path, receipt });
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
        try testing.expectEqualStrings(try std.fmt.allocPrint(arena,
            \\zzzbench compare: could not write all of the engines' output: NotDir
            \\zzzbench compare: could not write {0s}/result.json: IsDir
            \\zzzbench compare: receipt at {0s} is incomplete
            \\
        , .{root}), result.stderr);
        try runs.access(io, try std.fmt.allocPrint(arena, "{s}/SUMMARY.md", .{receipt}), .{});
    }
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
