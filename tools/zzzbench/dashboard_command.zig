//! `zzzbench [ENDPOINT]`: opens the devices, checks that this Mac's engine can
//! run on it, and hands both to a dashboard session.

const std = @import("std");

const cli = @import("cli.zig");
const engine_mod = @import("engine.zig");
const events = @import("session/events.zig");
const host_engine = @import("host_engine.zig");
const model_sync = @import("model_sync.zig");
const open_devices = @import("open_devices.zig");
const tty = @import("tty.zig");
const Peer = @import("peer.zig").Peer;
const Session = @import("session/session.zig").Session;

/// Runs the dashboard until the operator quits. `argv0` is the bench's own
/// name, for finding the engine installed with it.
pub fn run(init: std.process.Init, argv0: []const u8, wanted: cli.Dashboard) !cli.ExitStatus {
    const allocator = init.gpa;
    // A development engine is looked for under it, at `zig-out/bin/zzz`.
    const workspace_path = try std.process.currentPathAlloc(init.io, allocator);
    defer allocator.free(workspace_path);
    const engine = host_engine.find(init, argv0, workspace_path, wanted.engine_bin) orelse return .setup;

    var peer_buf: [cli.max_peers]Peer = undefined;
    const opened = open_devices.open(init, workspace_path, wanted.endpoint, wanted.probes.slice(), wanted.discovery, &peer_buf) catch |err| {
        open_devices.reportError(err, open_devices.namedDevices(wanted.discovery));
        return open_devices.failureStatus(err);
    };
    const model_targets = opened.model_targets[0..opened.model_target_count];

    // The Mac's runs come from its engine. One built for another CPU tier is
    // refused here, where the reason can be read; at `r` the other devices
    // would start and the Mac would quietly not.
    if (engine.path.len > 0 and hostSelected(model_targets)) {
        const mismatch = engine_mod.hostMismatch(allocator, init.io, engine.path) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| {
                tty.diag("zzzbench: engine check failed: {s}\n", .{@errorName(e)});
                return .setup;
            },
            else => null,
        };
        if (mismatch) |fit| {
            tty.diag(
                "zzzbench: this Mac's engine ({f}) is built for {s} CPUs but this Mac is {s}; {s}. {s}\n",
                .{
                    tty.safe(engine.path),
                    @tagName(fit.built),
                    @tagName(fit.host),
                    fit.reason(),
                    if (engine.named)
                        "Pass --engine-bin a build for this Mac, or drop it and ZZZBENCH_ENGINE_BIN to use the package's"
                    else
                        "`zig build zzzbench` packages an engine for each Mac tier, or pass --engine-bin a build for this Mac",
                },
            );
            return .setup;
        }
    }

    const cache_root = try model_sync.cacheRoot(init.arena.allocator(), workspace_path, init.environ_map);
    var opts = wanted;
    opts.endpoint = opened.endpoint;
    opts.engine_bin = engine.path;
    var session = Session.init(
        opts,
        peer_buf[0..opened.peer_count],
        model_targets,
        allocator,
        init.io,
        workspace_path,
        cache_root,
        init.environ_map,
    );
    // The session owns the peers from here, whether or not `connect` succeeds.
    defer session.deinit();
    session.connect() catch |e| {
        // The endpoint can carry a discovery-supplied hostname.
        tty.diag(
            "zzzbench: cannot connect to {f}: {s}\n  is zzzprobe running?\n",
            .{ tty.safe(opened.endpoint), @errorName(e) },
        );
        return .setup;
    };

    events.run(&session) catch |err| switch (err) {
        // Explained on stderr by the code that raised it.
        error.ModelNotFound,
        error.ModelAmbiguous,
        error.ModelScanFailed,
        error.ModelSyncFailed,
        error.ModelSelectFailed,
        error.ModelSelectionUnavailable,
        error.UnsupportedDecodeModel,
        => return .setup,
        error.OutputNotWritable => {
            tty.diag("zzzbench: cannot draw the dashboard: {s}\n", .{@errorName(err)});
            return .setup;
        },
        error.PollFailed => return .failed,
        else => return err,
    };
    return .success;
}

/// Whether this Mac is one of the session's devices.
fn hostSelected(targets: []const model_sync.Target) bool {
    for (targets) |target| {
        if (target.kind == .host) return true;
    }
    return false;
}

/// The built bench on a terminal, showing the dashboard of a stand-in probe.
const BuiltDashboard = struct {
    const process = @import("process.zig");
    const proto = @import("proto");
    const stand_in = @import("stand_in.zig");
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    probe: stand_in.Probe,
    terminal: stand_in.Terminal,
    environ: std.process.Environ.Map,
    /// What goes ahead of the bench on its command line, and becomes it.
    launcher: []const []const u8 = &.{},

    fn init() !BuiltDashboard {
        var probe: stand_in.Probe = try .init();
        errdefer probe.deinit();
        probe.stays = true;
        var terminal: stand_in.Terminal = try .init();
        errdefer terminal.deinit();
        var environ: std.process.Environ.Map = .init(gpa);
        errdefer environ.deinit();
        try environ.put("PATH", "/no-such-zzzbench-test-path");
        return .{ .probe = probe, .terminal = terminal, .environ = environ };
    }

    fn deinit(self: *BuiltDashboard) void {
        self.environ.deinit();
        self.terminal.deinit();
        self.probe.deinit();
    }

    const Event = union(enum) {
        signal: std.posix.SIG,
        key: u8,
        /// The terminal takes no output, or takes it again.
        hold,
        release,
        /// Nothing is sent before the terminal has its first mode back.
        first_mode,
    };

    /// How it ends, with `options` on its command line, once it has drawn a
    /// frame and then got all of `sent`. With `said` its stderr is a pipe, and
    /// what it says there goes to `said`.
    fn run(self: *BuiltDashboard, options: []const []const u8, sent: []const Event, said: ?*std.Io.Writer.Allocating) !std.process.Child.Term {
        const hello: proto.Hello = .{ .capabilities = 0, .platform = proto.platform_android };
        self.probe.greeting = std.mem.asBytes(&hello);
        const argv = try std.mem.concat(gpa, []const u8, &.{ self.launcher, &.{ @import("test_options").zzzbench_exe, self.probe.endpoint }, options });
        defer gpa.free(argv);
        const thread = try std.Thread.spawn(.{}, stand_in.Probe.serve, .{&self.probe});
        // After the bench has gone, and its connection with it.
        defer thread.join();
        var child = try self.terminal.start(argv, &self.environ, if (said == null) .terminal else .pipe);
        defer process.cleanup(&child, io);
        for (sent) |event| {
            try self.terminal.waitFor(stand_in.Terminal.frame_end);
            switch (event) {
                .signal => |signal| try std.posix.kill(child.id.?, signal),
                .key => |key| try self.terminal.press(&.{key}),
                .hold => try self.terminal.hold(),
                .release => try self.terminal.release(),
                .first_mode => try self.terminal.waitForFirstMode(),
            }
        }
        const term = try self.terminal.finish(&child);
        if (said) |text| {
            var buf: [512]u8 = undefined;
            while (child.stderr.?.readStreaming(io, &.{&buf})) |n| {
                try text.writer.writeAll(buf[0..n]);
            } else |err| if (err != error.EndOfStream) return err;
        }
        return term;
    }
};

test "a signal ends the dashboard once the terminal is as it was, with the status it always had" {
    for (BuiltDashboard.stand_in.Terminal.ending_signals) |signal| {
        errdefer std.debug.print("with {t}\n", .{signal});
        var dashboard: BuiltDashboard = try .init();
        defer dashboard.deinit();
        const term = try dashboard.run(&.{}, &.{.{ .signal = signal }}, null);
        try std.testing.expectEqual(std.process.Child.Term{ .signal = signal }, term);
        _ = try dashboard.terminal.expectLeft(1);
    }
}

test "a terminal that takes no output has its mode back, and does not keep the dashboard from ending" {
    for ([_][]const BuiltDashboard.Event{
        &.{ .hold, .{ .signal = .TERM } },
        // Leaving waits for it, but not without a way to end that.
        &.{ .hold, .{ .key = 'q' }, .first_mode, .{ .signal = .TERM } },
    }) |sent| {
        var dashboard: BuiltDashboard = try .init();
        defer dashboard.deinit();
        try std.testing.expectEqual(std.process.Child.Term{ .signal = .TERM }, try dashboard.run(&.{}, sent, null));
    }
    // One that takes output again in time misses nothing.
    var dashboard: BuiltDashboard = try .init();
    defer dashboard.deinit();
    const term = try dashboard.run(&.{}, &.{ .hold, .{ .key = 'q' }, .first_mode, .release }, null);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
    _ = try dashboard.terminal.expectLeft(1);
}

test "a dashboard whose stdout goes away after its first frame says so, and exits with 2" {
    const process = BuiltDashboard.process;
    const proto = BuiltDashboard.proto;
    const net = @import("net_compat");
    const io = std.testing.io;
    var dashboard: BuiltDashboard = try .init();
    defer dashboard.deinit();
    var child = try process.spawn(io, .{
        .argv = &.{ @import("test_options").zzzbench_exe, dashboard.probe.endpoint },
        .environ_map = &dashboard.environ,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer process.cleanup(&child, io);

    var pending = [_]std.posix.pollfd{.{ .fd = dashboard.probe.listener, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(1, try std.posix.poll(&pending, 10_000));
    const probe = try net.accept(dashboard.probe.listener, null, null, 0);
    defer net.close(probe);
    const hello: proto.Hello = .{ .capabilities = 0, .platform = proto.platform_android };
    try std.testing.expectEqual(@sizeOf(proto.Hello), try net.write(probe, std.mem.asBytes(&hello)));
    pending[0].fd = child.stdout.?.handle;
    try std.testing.expectEqual(1, try std.posix.poll(&pending, 10_000));
    child.stdout.?.close(io);
    child.stdout = null;
    // Something new to draw.
    const frame = proto.sentinelFrame(1);
    try std.testing.expectEqual(@sizeOf(proto.TelemetryFrame), try net.write(probe, std.mem.asBytes(&frame)));

    const term = try process.wait(&child, io, .within(10 * std.time.ns_per_s));
    var buf: [512]u8 = undefined;
    const said = buf[0..try child.stderr.?.readStreaming(io, &.{&buf})];
    try std.testing.expectEqualStrings("zzzbench: cannot draw the dashboard: OutputNotWritable\n", said);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = @intFromEnum(cli.ExitStatus.setup) }, term);
}

test "a dashboard that has no stdout to be drawn on sends its probe nothing, and exits with 2" {
    const gpa = std.testing.allocator;
    var dashboard: BuiltDashboard = try .init();
    defer dashboard.deinit();
    const hello: BuiltDashboard.proto.Hello = .{ .capabilities = 0, .platform = BuiltDashboard.proto.platform_android };
    dashboard.probe.greeting = std.mem.asBytes(&hello);
    const thread = try std.Thread.spawn(.{}, BuiltDashboard.stand_in.Probe.serve, .{&dashboard.probe});
    const output = BuiltDashboard.process.capture(gpa, std.testing.io, &.{
        "/bin/sh", "-c", "exec \"$0\" \"$1\" 1>&-", @import("test_options").zzzbench_exe, dashboard.probe.endpoint,
    }, 5_000, &dashboard.environ);
    thread.join();
    const result = try output;
    defer result.deinit(gpa);
    try std.testing.expectEqual(null, dashboard.probe.failure);
    // It has a request, but nothing of a screen, which starts with an escape.
    try std.testing.expectEqual(null, std.mem.indexOfScalar(u8, dashboard.probe.received(), 0x1b));
    try std.testing.expectEqual(@intFromEnum(cli.ExitStatus.setup), result.term.exited);
    try std.testing.expectEqualStrings("zzzbench: cannot draw the dashboard: OutputNotWritable\n", result.stderr);
}

test "a signal the bench was started to ignore does not end the dashboard" {
    var dashboard: BuiltDashboard = try .init();
    defer dashboard.deinit();
    // As `nohup` does. The key would not arrive in the terminal's own mode.
    dashboard.launcher = &.{ "/bin/sh", "-c", "trap '' HUP; exec \"$0\" \"$@\"" };
    const term = try dashboard.run(&.{}, &.{ .{ .signal = .HUP }, .{ .key = 'q' } }, null);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
    _ = try dashboard.terminal.expectLeft(1);
}

test "why --model was refused is there to read once the dashboard has gone" {
    const refused: std.process.Child.Term = .{ .exited = @intFromEnum(cli.ExitStatus.setup) };
    const refusal = "zzzbench: --model 'nothing' matched no model.{0s}  `zzzbench models` lists them.{0s}";
    const options: []const []const u8 = &.{ "--engine-bin", "/no-such-engine", "--model", "nothing" };
    {
        var dashboard: BuiltDashboard = try .init();
        defer dashboard.deinit();
        try std.testing.expectEqual(refused, try dashboard.run(options, &.{}, null));
        try std.testing.expectStringEndsWith(try dashboard.terminal.expectLeft(1), std.fmt.comptimePrint(refusal, .{"\r\n"}));
        try std.testing.expectEqual(1, std.mem.count(u8, dashboard.terminal.drawn.written(), "matched no model"));
    }
    // A stderr that is not the terminal has it at once, and alone.
    var dashboard: BuiltDashboard = try .init();
    defer dashboard.deinit();
    var said: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer said.deinit();
    try std.testing.expectEqual(refused, try dashboard.run(options, &.{}, &said));
    _ = try dashboard.terminal.expectLeft(1);
    try std.testing.expectEqualStrings(std.fmt.comptimePrint(refusal, .{"\n"}), said.written());
    try std.testing.expectEqual(null, std.mem.indexOf(u8, dashboard.terminal.drawn.written(), "matched no model"));
}
