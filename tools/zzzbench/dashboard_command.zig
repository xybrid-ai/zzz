//! `zzzbench [ENDPOINT]`: opens the devices, checks that this Mac's engine can
//! run on it, and hands both to a dashboard session.

const std = @import("std");
const tui = @import("tuiz");

const cli = @import("cli.zig");
const engine_mod = @import("engine.zig");
const events = @import("session/events.zig");
const host_engine = @import("host_engine.zig");
const model_sync = @import("model_sync.zig");
const open_devices = @import("open_devices.zig");
const Peer = @import("peer.zig").Peer;
const Session = @import("session/session.zig").Session;

/// Runs the dashboard until the operator quits. `argv0` is the bench's own
/// name, for finding the engine installed with it.
pub fn run(init: std.process.Init, argv0: []const u8, wanted: cli.Dashboard) !cli.ExitStatus {
    const allocator = init.gpa;
    // The working directory: relative run output and the development
    // engine fallback (`zig-out/bin/zzz`) resolve against it.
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
                std.debug.print("zzzbench: engine check failed: {s}\n", .{@errorName(e)});
                return .setup;
            },
            else => null,
        };
        if (mismatch) |fit| {
            std.debug.print(
                "zzzbench: this Mac's engine ({s}) is built for {s} CPUs but this Mac is {s}; {s}. {s}\n",
                .{
                    engine.path,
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

    // `Session` must not move after `connect()`: it points into itself.
    // Declared here and only ever used through a pointer.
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
    // Armed before `connect()`, not after: the session owns the peers from
    // here whether or not the primary turns out to be reachable.
    defer session.deinit();
    session.connect() catch |e| {
        // The endpoint can carry a discovery-supplied hostname.
        var endpoint_buf: [256]u8 = undefined;
        std.debug.print(
            "zzzbench: cannot connect to {s}: {s}\n  is zzzprobe running?\n",
            .{ tui.sanitize.into(&endpoint_buf, opened.endpoint), @errorName(e) },
        );
        return .setup;
    };

    events.run(&session) catch |err| switch (err) {
        // Already explained on stderr by the code that raised it. A
        // stack trace would bury that, and a scripted capture wants a
        // non-zero exit it can test.
        error.ModelNotFound,
        error.ModelAmbiguous,
        error.ModelScanFailed,
        error.ModelSyncFailed,
        error.ModelSelectFailed,
        error.ModelSelectionUnavailable,
        error.UnsupportedDecodeModel,
        => return .setup,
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
