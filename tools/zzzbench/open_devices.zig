//! Opening the devices a command line names: those typed as endpoints, and
//! with discovery those it finds and the operator selects.
//!
//! This is setup only, before there is a session: nothing here keeps a
//! connection open. Changing the devices of a running session is
//! `session/devices.zig`.

const std = @import("std");

const cli = @import("cli.zig");
const discovery_setup = @import("discovery/setup.zig");
const model_sync = @import("model_sync.zig");
const ssh_config = @import("discovery/ssh_config.zig");
const ssh_discovery = @import("discovery/ssh.zig");
const ssh_transport = @import("ssh_transport.zig");
const tty = @import("tty.zig");
const Peer = @import("peer.zig").Peer;

/// Sets up the devices a command opens: those typed as `endpoint` and
/// `probes`, and with `discovery` those it finds and the user selects. The
/// result and `peer_buf` borrow from the arguments and the process arena.
pub fn open(
    init: std.process.Init,
    workspace_path: []const u8,
    endpoint: ?[]const u8,
    probes: []const cli.Probe,
    discovery: ?cli.Discovery,
    peer_buf: *[cli.max_peers]Peer,
) !discovery_setup.Result {
    const arena = init.arena.allocator();
    var opened: discovery_setup.Result = undefined;
    if (discovery) |wanted| {
        opened = try discover(init.gpa, arena, init.io, workspace_path, init.environ_map, wanted, endpoint, probes, peer_buf);
        std.debug.print("zzzbench: selected {d} discovered device{s}", .{
            opened.discovered_count,
            if (opened.discovered_count == 1) @as([]const u8, "") else "s",
        });
        if (opened.bootstrapped_count > 0) {
            std.debug.print(" ({d} probe{s} bootstrapped)", .{
                opened.bootstrapped_count,
                if (opened.bootstrapped_count == 1) @as([]const u8, "") else "s",
            });
        }
        std.debug.print("\n", .{});
    } else {
        for (probes, peer_buf[0..probes.len]) |probe, *peer| peer.* = .{ .label = probe.label, .endpoint = probe.endpoint };
        opened = .{
            .endpoint = endpoint orelse cli.default_endpoint,
            .peer_count = probes.len,
            .discovered_count = 0,
            .bootstrapped_count = 0,
            .model_targets = @splat(.{ .kind = .unsupported }),
            .model_target_count = @min(probes.len + 1, model_sync.max_targets),
        };
    }

    // Typed `ssh:` endpoints are set up the way discovery sets up the
    // hosts it finds: `ssh:HOST` is staged first, and either form can take
    // a model, since its host is in it.
    for (0..opened.peer_count + 1) |index| {
        const device_endpoint = if (index == 0) &opened.endpoint else &peer_buf[index - 1].endpoint;
        const target: ?*model_sync.Target = if (index < opened.model_target_count) &opened.model_targets[index] else null;
        try typedSsh(init.gpa, arena, init.io, workspace_path, device_endpoint, target);
    }
    return opened;
}

/// Finds the devices this session opens, configured SSH hosts among them, and
/// sets them up. `arena` owns the strings it adds to the result and `peer_buf`.
fn discover(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    workspace_path: []const u8,
    environ: *const std.process.Environ.Map,
    discovery: cli.Discovery,
    endpoint: ?[]const u8,
    probes: []const cli.Probe,
    peer_buf: []Peer,
) !discovery_setup.Result {
    const ssh_hosts = try ssh_discovery.configuredHosts(gpa, arena, io, environ.get("HOME"), environ.get("XDG_CONFIG_HOME"));
    const config_hosts = try ssh_config.hosts(gpa, arena, io, environ.get("HOME"), environ.get("XDG_CONFIG_HOME"), ssh_hosts);
    return discovery_setup.run(gpa, arena, io, workspace_path, discovery, endpoint, probes, peer_buf, ssh_hosts, config_hosts);
}

/// The status `open` failing with `err` ends the command with. A picker closed
/// without a choice is an answer; every other way device setup ends early is
/// a failure to set up.
pub fn failureStatus(err: anyerror) cli.ExitStatus {
    return if (err == error.SelectionCancelled) .success else .setup;
}

test "cancelling the device picker is not an error, failing to find a device is" {
    try std.testing.expectEqual(cli.ExitStatus.success, failureStatus(error.SelectionCancelled));
    for ([_]anyerror{ error.NoDevices, error.AdbMissing, error.SshLoginCancelled, error.OutOfMemory }) |err| {
        try std.testing.expectEqual(cli.ExitStatus.setup, failureStatus(err));
    }
}

/// A typed `ssh:` endpoint, set up as discovery sets up a host it finds.
/// A target discovery already filled is left as it is.
fn typedSsh(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    workspace_path: []const u8,
    endpoint: *[]const u8,
    target: ?*model_sync.Target,
) !void {
    const bare = ssh_transport.bareHost(endpoint.*);
    endpoint.* = try discovery_setup.resolveSshEndpoint(gpa, arena, io, workspace_path, endpoint.*);
    if (target) |slot| slot.* = try typedSshTarget(arena, slot.*, endpoint.*, bare);
}

/// The model target of a typed endpoint once `discovery_setup.resolveSshEndpoint` has run;
/// `staged_host` is set when it was typed as `ssh:HOST` and staged. That
/// one is named `ssh:HOST`, as discovery names a host, so it is staged
/// again if it drops off (`DeviceSet.needsPreparing`). An `ssh:HOST:DIR`
/// names its own directory and has no id: it is only ever reconnected.
/// Both take models, which go to the host in the endpoint.
fn typedSshTarget(
    arena: std.mem.Allocator,
    current: model_sync.Target,
    endpoint: []const u8,
    staged_host: ?[]const u8,
) !model_sync.Target {
    if (current.kind != .unsupported) return current;
    _ = ssh_transport.parse(endpoint) catch return current;
    return .{ .kind = .ssh, .id = if (staged_host) |host| try ssh_discovery.idFor(arena, host) else "" };
}

test "typed ssh endpoints take models; only a staged one is named for staging again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const endpoint = "ssh:pi@board.example:/home/pi/.cache/zzzbench/zzz-1a2b3c4d5e6f";
    const staged = try typedSshTarget(arena.allocator(), .{ .kind = .unsupported }, endpoint, "pi@board.example");
    try std.testing.expectEqual(model_sync.Kind.ssh, staged.kind);
    try std.testing.expectEqualStrings("ssh:pi@board.example", staged.id);
    const named = try typedSshTarget(arena.allocator(), .{ .kind = .unsupported }, "ssh:pi:/srv/zzz", null);
    try std.testing.expectEqual(model_sync.Kind.ssh, named.kind);
    try std.testing.expectEqualStrings("", named.id);
    // Not SSH, or already set up by discovery: left as it was.
    try std.testing.expectEqual(model_sync.Kind.unsupported, (try typedSshTarget(arena.allocator(), .{ .kind = .unsupported }, "tcp:7780", null)).kind);
    const discovered = try typedSshTarget(arena.allocator(), .{ .kind = .ssh, .id = "ssh:pi" }, endpoint, null);
    try std.testing.expectEqualStrings("ssh:pi", discovered.id);
}

/// The IDs `--devices` named, for `reportError`.
pub fn namedDevices(discovery: ?cli.Discovery) []const u8 {
    return if (discovery) |wanted| wanted.devices else "";
}

/// Say on stderr why `open` or a listing failed, and what to do about it.
pub fn reportError(err: anyerror, named_devices: []const u8) void {
    switch (err) {
        error.InteractiveSelectionNeedsTty => std.debug.print(
            "zzzbench: device selection needs a terminal; use --devices ID[,ID...] or --all\n",
            .{},
        ),
        error.DeviceNotFound => std.debug.print(
            "zzzbench: --devices contains an unknown id ('{f}'); run `zzzbench devices`\n",
            .{tty.safe(named_devices)},
        ),
        error.DeviceUnavailable => std.debug.print(
            "zzzbench: selected device is not ready ('{f}'); run `zzzbench devices` to inspect its transport state\n",
            .{tty.safe(named_devices)},
        ),
        error.AdbMissing => std.debug.print("zzzbench: Android discovery requires `adb` on PATH\n", .{}),
        error.AdbDevicesFailed => std.debug.print("zzzbench: `adb devices -l` failed\n", .{}),
        error.DevicectlMissing => std.debug.print("zzzbench: iOS discovery requires `xcrun devicectl`\n", .{}),
        error.DevicectlDevicesFailed => std.debug.print("zzzbench: `xcrun devicectl list devices` failed\n", .{}),
        error.NoDevices, error.NoDevicesSelected => std.debug.print(
            "zzzbench: no selectable devices found; run `zzzbench devices` to inspect discovery\n",
            .{},
        ),
        error.TooManyDevices => std.debug.print(
            "zzzbench: selection exceeds the five-device dashboard limit\n",
            .{},
        ),
        error.SelectionCancelled => std.debug.print("zzzbench: device selection cancelled\n", .{}),
        error.ProbeBootstrapFailed => std.debug.print(
            "zzzbench: Android probe launch did not pass its Hello handshake; inspect the workspace probe.log under /data/local/tmp/zzz-*\n",
            .{},
        ),
        error.IncompatibleProbeRunning => std.debug.print(
            "zzzbench: another probe is still holding this Android port. It does not match\n" ++
                "  the supplied runtime, so it cannot be reused for this benchmark.\n" ++
                "  Stop it on the device and retry, or rerun with --replace-probe to stop it.\n",
            .{},
        ),
        else => std.debug.print("zzzbench: device setup failed: {s}\n", .{@errorName(err)}),
    }
}
