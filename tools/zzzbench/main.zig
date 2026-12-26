//! zzzbench — TUI bench client.
//!
//! Connects to one or more `zzzprobe` telemetry daemons, renders a
//! live dashboard, and can ask each probe (or a host-local binary) to
//! run a benchmark.
//!
//! Structure:
//!   cli.zig            argument parsing
//!   compare_command.zig  headless `compare` and the dashboard's `--vs`
//!   wire.zig           socket plumbing + frame extraction
//!   engine.zig         engine state and the host-local runner
//!   peer.zig           one comparison device
//!   discovery/         --auto-android / --auto-ios device discovery
//!   probe_test.zig     --probe-test wire diagnostic
//!   logos_preview.zig  --logos artwork availability
//!   ui/                everything that draws (see ui/dashboard.zig)
//!   tuiz package      the reusable terminal toolkit ui/ draws with
//!
//! This file is the event loop: poll sockets, stdin, and the engine
//! pipe; fold what arrives into `Session`; redraw on event edges.
//!
//! Run:
//!   # terminal A:
//!   /absolute/path/to/zzzprobe /tmp/zzzprobe.sock
//!   # terminal B:
//!   zig build zzzbench -- /tmp/zzzprobe.sock

const builtin = @import("builtin");
const std = @import("std");
const proto = @import("proto");
const net = @import("net_compat");
const time_compat = @import("time_compat");
const tui = @import("tuiz");

const cli = @import("cli.zig");
const compare_command = @import("compare_command.zig");
const device_picker = @import("device_picker.zig");
const engine_mod = @import("engine.zig");
const bundle = @import("bundle.zig");
const engine_manifest = @import("engine_manifest.zig");
const engine_registry = @import("engine_registry.zig");
const device_comparison = @import("device_comparison.zig");
const device = @import("discovery/device.zig");
const logos_preview = @import("logos_preview.zig");
const model_catalog = @import("model_catalog.zig");
const model_picker = @import("model_picker.zig");
const model_selection = @import("model_selection.zig");
const params_editor = @import("params_editor.zig");
const picker_screen = @import("ui/picker_screen.zig");
const model_sync = @import("model_sync.zig");
const peer_mod = @import("peer.zig");
const probe_test = @import("probe_test.zig");
const run_policy = @import("run_policy.zig");
const RunPolicy = run_policy.RunPolicy;
const tty = @import("tty.zig");
const wire = @import("wire.zig");
const ssh_transport = @import("ssh_transport.zig");
const ssh_client = @import("ssh_client.zig");
const ssh_check = @import("ssh_check.zig");
const ssh_check_worker = @import("ssh_check_worker.zig");
const ssh_askpass = @import("ssh_askpass.zig");
const ssh_login = @import("ssh_login.zig");
const Peer = peer_mod.Peer;
const Series = @import("series.zig").Series;
const Output = @import("output.zig").Output;

const catalog = @import("discovery/catalog.zig");
const discovery_setup = @import("discovery/setup.zig");
const host_probe = @import("discovery/host_probe.zig");
const ssh_discovery = @import("discovery/ssh.zig");
const bootstrap_ssh = @import("discovery/bootstrap_ssh.zig");
const ssh_checks = @import("discovery/ssh_checks.zig");
const ssh_config = @import("discovery/ssh_config.zig");
const remote_digest = @import("remote_digest.zig");
const ssh_store = @import("ssh_store.zig");

const credit_mod = @import("ui/credit.zig");
const dashboard = @import("ui/dashboard.zig");
const logos = @import("ui/logos.zig");
const theme = @import("ui/theme.zig");
const UiState = @import("ui/state.zig").UiState;

/// Poll ceiling, so flash messages expire and the screen stays
/// responsive even when every probe is silent.
const poll_timeout_ms: i32 = 100;

/// Engine reports arrive faster than renders when a slow terminal
/// gates the loop through stdout backpressure. A one-frame buffer
/// drained 64 B per cycle falls minutes behind and the TUI replays a
/// long-dead run; this holds a burst and the drain loop catches up.
const report_burst_frames: usize = 64;

/// How long `--model` waits for peers to finish connecting before
/// planning where the model goes. Long enough for an adb-forwarded
/// probe to answer, short enough that a genuinely absent peer does not
/// stall a scripted capture.
const settle_deadline_ms: usize = 3000;
const settle_step_ms: usize = 50;

/// Fallback size when the winsize ioctl fails (non-tty stdout, odd
/// harness), so piped runs still produce readable output.
const default_winsize = std.posix.winsize{ .col = 86, .row = 24, .xpixel = 0, .ypixel = 0 };

/// Exits with a `cli.ExitStatus` code. An error nothing below explains is
/// returned for its trace, which Zig ends with exit 1: a failed run.
pub fn main(init: std.process.Init) !u8 {
    // A login's first step on its way to ssh (`ssh_login`), not a bench.
    ssh_login.terminalTrampoline(init.minimal.args.vector, init.minimal.environ.block.slice.ptr);
    // OpenSSH runs this executable as the askpass program of every ssh the
    // bench starts (`ssh_askpass`). That run answers and exits before any
    // of the bench's own setup.
    if (ssh_askpass.active(init.environ_map)) {
        const askpass_args = try init.minimal.args.toSlice(init.arena.allocator());
        ssh_askpass.run(init.environ_map, askpass_args);
    }
    ssh_transport.setIo(init.io);
    ssh_transport.setEnviron(sshEnviron(init));
    // Last of all, after every session has been closed: each SSH session's
    // ssh gets a few seconds to leave, so none stays behind on this machine.
    defer ssh_transport.shutdownAll(ssh_transport.shutdown_wait_ns);
    return @intFromEnum(try bench(init));
}

/// The command itself. Every way out returns a status or an error, never
/// `std.process.exit`, so what each step opened is closed on the way.
fn bench(init: std.process.Init) !cli.ExitStatus {
    // Debug builds get the leak-checking allocator; release builds a fast one.
    const allocator = init.gpa;

    const args = try init.minimal.args.toSlice(allocator);
    defer allocator.free(args);

    if (args.len > 1 and std.mem.eql(u8, args[1], ssh_check_worker.flag)) {
        ssh_check_worker.run(allocator, init.io, args[2..]) catch |err| {
            std.debug.print("zzzbench SSH check worker: {s}\n", .{@errorName(err)});
            ssh_transport.shutdownAll(ssh_transport.shutdown_wait_ns);
            ssh_check_worker.reportError(init.io, err);
            return .setup;
        };
        return .success;
    }

    var diag: cli.Diagnostic = .none;
    const command = cli.parse(args, &diag) catch {
        diag.report();
        return .setup;
    };
    const argv0: []const u8 = if (args.len > 0) args[0] else "";
    return switch (command) {
        .help => printUsage(init.io),
        .logos => showLogos(),
        .dashboard => |wanted| openDashboard(init, argv0, wanted),
        // `--vs` on the dashboard is the same coordinator with a screen in
        // front of it, not a second implementation.
        .comparison_screen => |wanted| compareEngines(init, argv0, wanted, .screen),
        .compare => |wanted| compareEngines(init, argv0, wanted.comparison, if (wanted.json) .json else .table),
        .devices => |list| showDevices(init, list),
        .models => |list| showModels(init, list),
        .engines => |list| showEngines(init, list),
        .ssh_check => |check| checkSsh(init, check),
        .probe_test => |targets| testProbes(init, targets),
    };
}

fn printUsage(io: std.Io) !cli.ExitStatus {
    var stdout_buf: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buf);
    try stdout.interface.writeAll(cli.usage);
    try stdout.interface.flush();
    return .success;
}

fn showLogos() cli.ExitStatus {
    logos_preview.run() catch |e| {
        std.debug.print("zzzbench --logos: {s}\n", .{@errorName(e)});
        return .setup;
    };
    return .success;
}

fn showDevices(init: std.process.Init, list: cli.DeviceList) cli.ExitStatus {
    if (!findSsh(init)) return .setup;
    listDevices(init.gpa, init.arena.allocator(), init.io, init.environ_map, list) catch |err| {
        reportDiscoveryError(err, "");
        return .setup;
    };
    return .success;
}

fn showModels(init: std.process.Init, list: cli.ModelList) !cli.ExitStatus {
    const workspace_path = try std.process.currentPathAlloc(init.io, init.gpa);
    defer init.gpa.free(workspace_path);
    listModels(init.gpa, init.arena.allocator(), init.io, workspace_path, init.environ_map, list.json) catch |err| {
        var reason_buf: [128]u8 = undefined;
        std.debug.print("zzzbench: model discovery failed: {s}\n", .{model_catalog.describeError(&reason_buf, err)});
        return .setup;
    };
    return .success;
}

fn showEngines(init: std.process.Init, list: cli.EngineList) cli.ExitStatus {
    var diagnostic: engine_manifest.Diagnostic = .{};
    listEngines(init.gpa, init.arena.allocator(), init.io, init.environ_map, list, &diagnostic) catch |err| {
        compare_command.reportEngineRegistryError(err, diagnostic);
        return .setup;
    };
    return .success;
}

fn checkSsh(init: std.process.Init, check: cli.SshCheck) cli.ExitStatus {
    if (!findSsh(init)) return .setup;
    // Exit 1 is reserved for a failed lifecycle assertion; a check that
    // could not finish is incomplete.
    const code = ssh_check.run(init, check.host, check.json) catch |err| {
        std.debug.print("zzzbench ssh check: {s}\n", .{@errorName(err)});
        return .setup;
    };
    return .fromCode(code);
}

fn testProbes(init: std.process.Init, targets: cli.ProbeTest) !cli.ExitStatus {
    if (!findSsh(init)) return .setup;
    const workspace_path = try std.process.currentPathAlloc(init.io, init.gpa);
    defer init.gpa.free(workspace_path);
    var peer_buf: [cli.max_peers]Peer = undefined;
    const opened = openDevices(init, workspace_path, targets.endpoint, targets.probes.slice(), targets.discovery, &peer_buf) catch |err| {
        reportDiscoveryError(err, namedDevices(targets.discovery));
        return discoveryStatus(err);
    };
    const code = probe_test.run(opened.endpoint, peer_buf[0..opened.peer_count]) catch |e| {
        std.debug.print("zzzbench probe-test: {s}\n", .{@errorName(e)});
        return .setup;
    };
    return .fromCode(code);
}

fn compareEngines(
    init: std.process.Init,
    argv0: []const u8,
    wanted: cli.Comparison,
    view: enum { screen, table, json },
) !cli.ExitStatus {
    if (!findSsh(init)) return .setup;
    const workspace_path = try std.process.currentPathAlloc(init.io, init.gpa);
    defer init.gpa.free(workspace_path);
    const engine = findHostEngine(init, argv0, workspace_path, wanted.engine_bin) orelse return .setup;
    var opts = wanted;
    opts.engine_bin = engine.path;
    opts.engine_bin_override = engine.named;
    const arena = init.arena.allocator();
    const ended: anyerror!void = switch (view) {
        .screen => compare_command.runComparisonScreen(init.gpa, arena, init.io, init.environ_map, workspace_path, opts),
        .table, .json => compare_command.runComparison(init.gpa, arena, init.io, init.environ_map, workspace_path, opts, view == .json),
    };
    ended catch |err| {
        compare_command.reportComparisonError(err);
        return .setup;
    };
    return .success;
}

fn openDashboard(init: std.process.Init, argv0: []const u8, wanted: cli.Dashboard) !cli.ExitStatus {
    const allocator = init.gpa;
    if (!findSsh(init)) return .setup;
    // The working directory: relative run output and the development
    // engine fallback (`zig-out/bin/zzz`) resolve against it.
    const workspace_path = try std.process.currentPathAlloc(init.io, allocator);
    defer allocator.free(workspace_path);
    const engine = findHostEngine(init, argv0, workspace_path, wanted.engine_bin) orelse return .setup;

    var peer_buf: [cli.max_peers]Peer = undefined;
    const opened = openDevices(init, workspace_path, wanted.endpoint, wanted.probes.slice(), wanted.discovery, &peer_buf) catch |err| {
        reportDiscoveryError(err, namedDevices(wanted.discovery));
        return discoveryStatus(err);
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

    // `Session` holds `hello_buf`, and `engine.model` slices into it,
    // so it must never be copied after `connect()`. Declared here and
    // only ever used through a pointer.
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
    // Armed before `connect()`, not after: discovery hands over peers
    // that already hold open sockets, and the session owns them from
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

    run(&session) catch |err| switch (err) {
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

/// The one `ssh` every host is reached with, looked up once. False when the
/// lookup itself failed, which it has reported; a missing or unusable client
/// is reported by what needs it.
fn findSsh(init: std.process.Init) bool {
    const client = ssh_client.Client.init(init.arena.allocator(), init.io, init.environ_map.get("PATH")) catch |err| {
        std.debug.print("zzzbench: ssh lookup failed: {s}\n", .{@errorName(err)});
        return false;
    };
    ssh_transport.setClient(client);
    return true;
}

/// The engine this computer runs. `path` is empty when there is none.
const HostEngine = struct {
    path: []const u8,
    /// With `--engine-bin` or in the environment, not found with the bench.
    named: bool,
};

/// Both the build launcher and an installed TUI can find the local runner
/// automatically. One named on the command line always wins, then the
/// environment's. The path borrows from either or is in the process arena.
/// Null when the lookup failed, which it has reported.
fn findHostEngine(init: std.process.Init, argv0: []const u8, workspace_path: []const u8, typed: []const u8) ?HostEngine {
    const named = if (typed.len > 0) typed else init.environ_map.get("ZZZBENCH_ENGINE_BIN") orelse "";
    if (named.len > 0) return .{ .path = named, .named = true };
    const found = installedEngine(init, argv0, workspace_path) catch |err| {
        std.debug.print("zzzbench: engine lookup failed: {s}\n", .{@errorName(err)});
        return null;
    };
    return .{ .path = found orelse "", .named = false };
}

fn installedEngine(init: std.process.Init, argv0: []const u8, workspace_path: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    const arena = init.arena.allocator();
    // Where this executable is, not what it was called. Started by
    // name through `PATH`, argv[0] is a bare `zzzbench` with no
    // directory in it, and the runner installed beside it was never
    // looked for.
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_path = if (std.process.executablePath(init.io, &exe_buf)) |len| exe_buf[0..len] else |_| argv0;
    // `bin/zzz` is an `apple_m1` build, which the engine's own feature
    // guard refuses on a Mac with i8mm: those take the bundle's i8mm one.
    if (bundle.hostTier()) |tier| {
        const bundled = bundle.hostEngine(arena, init.io, exe_path, workspace_path, tier) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => null,
        };
        if (bundled) |path| return path;
    }
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = engine_mod.defaultBin(init.io, exe_path, workspace_path, null, &path_buf) orelse return null;
    return try arena.dupe(u8, path);
}

/// Sets up the devices a command opens: those typed as `endpoint` and
/// `probes`, and with `discovery` those it finds and the user selects. The
/// result and `peer_buf` borrow from the arguments and the process arena.
fn openDevices(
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
        opened = try discoverDevices(init.gpa, arena, init.io, workspace_path, init.environ_map, wanted, endpoint, probes, peer_buf);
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
fn discoverDevices(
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

/// A picker closed without a choice is an answer; every other way device
/// setup ends early is a failure to set up.
fn discoveryStatus(err: anyerror) cli.ExitStatus {
    return if (err == error.SelectionCancelled) .success else .setup;
}

test "cancelling the device picker is not an error, failing to find a device is" {
    try std.testing.expectEqual(cli.ExitStatus.success, discoveryStatus(error.SelectionCancelled));
    for ([_]anyerror{ error.NoDevices, error.AdbMissing, error.SshLoginCancelled, error.OutOfMemory }) |err| {
        try std.testing.expectEqual(cli.ExitStatus.setup, discoveryStatus(err));
    }
}

/// The environment of every ssh but a login: this one's, with this
/// executable as the askpass program that answers no question
/// (`ssh_askpass`). Null when the bench cannot name its own path; ssh then
/// inherits the environment as it is, and BatchMode still covers the ssh
/// the bench starts, if not a ProxyJump's hop.
fn sshEnviron(init: std.process.Init) ?*const std.process.Environ.Map {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = std.process.executablePath(init.io, &exe_buf) catch return null;
    const arena = init.arena.allocator();
    const map = arena.create(std.process.Environ.Map) catch return null;
    map.* = ssh_askpass.guarded(arena, init.environ_map, exe_buf[0..len]) catch return null;
    return map;
}

/// Whether this Mac is one of the session's devices.
fn hostSelected(targets: []const model_sync.Target) bool {
    for (targets) |target| {
        if (target.kind == .host) return true;
    }
    return false;
}

fn listModels(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    workspace_path: []const u8,
    environ: *const std.process.Environ.Map,
    json: bool,
) !void {
    const models = try model_catalog.scan(gpa, arena, io, .{
        .workspace_path = workspace_path,
        .home = environ.get("HOME"),
        .config_home = environ.get("XDG_CONFIG_HOME"),
    });
    var stdout_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buf);
    if (json) try model_catalog.writeJson(&stdout.interface, models) else try model_catalog.writeTable(&stdout.interface, models);
    try stdout.interface.flush();
}

fn listEngines(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    list: cli.EngineList,
    diagnostic: *engine_manifest.Diagnostic,
) !void {
    const manifests = try engine_registry.load(gpa, arena, io, .{
        .home = environ.get("HOME"),
        .config_home = environ.get("XDG_CONFIG_HOME"),
        .engine_dirs = list.engine_dirs.slice(),
    }, diagnostic);
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    if (list.json) {
        try engine_registry.writeJson(&stdout.interface, manifests);
    } else {
        try engine_registry.writeTable(&stdout.interface, manifests);
    }
    try stdout.interface.flush();
}

fn listDevices(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    list: cli.DeviceList,
) !void {
    const ssh_hosts = try ssh_discovery.configuredHosts(gpa, arena, io, environ.get("HOME"), environ.get("XDG_CONFIG_HOME"));
    const config_hosts = try ssh_config.hosts(gpa, arena, io, environ.get("HOME"), environ.get("XDG_CONFIG_HOME"), ssh_hosts);
    var search_status = device_picker.SearchStatus.begin(discovery_setup.searchScope(list.platform, ssh_hosts.len + config_hosts.len > 0));
    defer search_status.clear();
    const inventory = try catalog.scan(gpa, arena, io, discovery_setup.catalogFilter(list.platform), ssh_hosts, config_hosts);
    const candidates = inventory.candidates;
    // A listing has no group to open: the SSH config hosts ssh reaches by
    // itself are asked now, a few at a time; those behind a ProxyCommand stay
    // unchecked, as they do until a launch.
    var checks = try ssh_checks.Checks.init(gpa, arena, io, candidates);
    defer checks.finish(candidates);
    checks.runNow(candidates, try catalog.configRows(arena, candidates));
    search_status.clear();
    var stdout_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buf);
    if (list.json) {
        try catalog.writeJson(&stdout.interface, candidates);
    } else {
        try catalog.writeTable(&stdout.interface, candidates);
    }
    try stdout.interface.flush();
    if (inventory.unlisted.notice()) |notice| std.debug.print("zzzbench: {s}\n", .{notice});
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
/// again if it drops off (`Session.needsPreparing`). An `ssh:HOST:DIR`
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

/// The IDs `--devices` named, for `reportDiscoveryError`.
fn namedDevices(discovery: ?cli.Discovery) []const u8 {
    return if (discovery) |wanted| wanted.devices else "";
}

fn reportDiscoveryError(err: anyerror, named_devices: []const u8) void {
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

/// The model picker's answer for an SSH primary with no model target: the
/// host-local runner must not stand in for another machine.
const ssh_model_refusal = "model picker unavailable: no model target for this SSH device, " ++
    "and this Mac's runner cannot stand in for it";

/// Live state for one bench session: the primary connection, the
/// sample histories, the engine, and everything the UI reads.
const Session = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    peers: []Peer,
    model_targets: []const model_sync.Target,
    model_paths: [model_sync.max_targets][]const u8 = @splat(""),
    workspace_path: []const u8,
    cache_root: []const u8,
    home: ?[]const u8,
    config_home: ?[]const u8,
    environ: *const std.process.Environ.Map,
    launch_options: cli.Dashboard,

    engine: engine_mod.Engine,
    compare: ?engine_mod.Engine,
    runner: engine_mod.Runner,
    engine_bin: []const u8,
    engine_model: []const u8,
    /// Owns the chosen model and its paths on the devices. `adoptSelection`
    /// points the fields that borrow from it at a new one; `replaceDevices`
    /// moves it to the session it builds; `deinit` frees it.
    selection: model_selection.Selection = .{},
    model_sync_required: bool = false,
    /// Title-bar model name to use when the probe's Hello carries
    /// none. Held separately rather than assigned once, because
    /// `engine.model` is overwritten with a slice into `hello_buf` on
    /// every Hello — on a reconnect whose Hello has no name, the old
    /// slice would point into a refilled buffer and render garbage.
    fallback_model_name: []const u8,

    /// The mark `--logo` named, resolved once at parse time.
    logo: ?logos.Named,
    logo_at: cli.LogoAt,
    /// `--credit` override for the plate's middle line.
    credit_line: []const u8,
    /// Which multi-device layout to draw.
    multi: cli.Multi,
    /// `--prompt`: what every engine in the window is asked to
    /// continue. Empty leaves them on their synthetic sequence, in
    /// which case there is no text worth showing.
    prompt: []const u8,
    /// What each device is asked to run, indexed like `model_targets`
    /// and the socket list. One per device on purpose — see
    /// `run_policy.zig`.
    policies: [model_sync.max_targets]RunPolicy,
    /// `--model`: a choice made on the command line instead of through
    /// the picker, applied once the alternate screen is up.
    pending_model: []const u8,
    /// Set once the host engine's build mode has been reported, so a
    /// long session does not repeat the warning every poll.
    warned_build_mode: bool = false,
    /// Whether this device's thread count was chosen by the operator
    /// (`--threads`, or the params grid) rather than left at the
    /// default. A chosen value is never overwritten by what the device
    /// reports about itself.
    threads_pinned: [model_sync.max_targets]bool,

    ui: UiState = .{},

    /// An empty Hello until a probe sends one, never `undefined`: the
    /// dashboard reads the names in here on every frame, and a session
    /// installed by `c` is drawn before its primary has connected — or
    /// if it never does. Undefined, that frame showed whatever the
    /// previous session left in this memory, under the new device.
    hello_buf: [@sizeOf(proto.Hello)]u8 align(@alignOf(proto.Hello)) = std.mem.toBytes(proto.Hello{}),
    sock_opt: ?std.posix.fd_t = null,
    read_buf: [proto.max_frame_bytes]u8 align(@alignOf(proto.TelemetryFrame)) = undefined,
    read_pos: usize = 0,
    /// When anything last arrived on the connection: the measure of a
    /// session gone quiet (`wire.silentTooLong`).
    last_heard_ns: i128 = 0,
    next_retry_at_ns: i128 = 0,
    backoff_ms: i64 = wire.reconnect_min_ms,
    /// When to say again that an SSH login has ended (`remindLogin`).
    login_reminder_at_ns: i128 = 0,

    /// Sentinel frame (dashes everywhere) rather than zeroes, so the
    /// first paint reads "no data yet" instead of fake 0% / 0°C.
    current: proto.TelemetryFrame = proto.sentinelFrame(0),
    hardware_info: proto.HardwareInfo = .{},
    have_hardware_info: bool = false,

    /// The hero's two lanes. Both are pushed on the same telemetry
    /// tick, so column N of one lane covers the same instant as column
    /// N of the other and the pair can be read against each other
    /// vertically.
    tok_lane: Series = .{},
    prime_lane: Series = .{},
    /// Per-report throughput for split view, retained after completion just
    /// like each peer's history. A fast Mac can finish between telemetry ticks.
    race_tok_series: Series = .{},

    /// Owns the device set a `c` press installed: the peer array, the
    /// targets, and their labels and endpoints. One generation at a
    /// time — `deinit` releases it, and `replaceDevices` runs `deinit`.
    /// Null while the session is still on the devices it was launched
    /// with, which `main` owns.
    device_arena: ?std.heap.ArenaAllocator = null,

    /// Burst buffer for the host-local engine's stdout. Sized to hold a
    /// run of reports *and* at least one whole frame of any kind — a
    /// buffer smaller than the largest legal frame would stall the pump
    /// on a frame it could never assemble.
    report_buf: [@max(report_burst_frames * @sizeOf(proto.EngineReport), proto.max_frame_bytes)]u8 align(@alignOf(proto.TelemetryFrame)) = undefined,
    report_pos: usize = 0,

    /// Text the host-local engine generated this run.
    output: Output = .{},

    fn init(
        opts: cli.Dashboard,
        peers: []Peer,
        model_targets: []const model_sync.Target,
        allocator: std.mem.Allocator,
        io: std.Io,
        workspace_path: []const u8,
        cache_root: []const u8,
        environ: *const std.process.Environ.Map,
    ) Session {
        // Local-engine fallback name: when the bench connects to a
        // probe with no engine of its own but is configured with
        // --engine-bin/--engine-model for the host dev loop, derive
        // the title-bar model name from the local engine path.
        const fallback = if (opts.engine_model.len > 0)
            proto.deriveModelName(opts.engine_model)
        else
            "";
        var engine = opts.engine;
        engine.model = fallback;
        return .{
            .io = io,
            .allocator = allocator,
            .endpoint = opts.endpoint orelse cli.default_endpoint,
            .peers = peers,
            .model_targets = model_targets,
            .workspace_path = workspace_path,
            .cache_root = cache_root,
            .home = environ.get("HOME"),
            .config_home = environ.get("XDG_CONFIG_HOME"),
            .environ = environ,
            .launch_options = opts,
            .engine = engine,
            .compare = opts.compare,
            .runner = .{ .allocator = allocator, .io = io },
            .engine_bin = opts.engine_bin,
            .engine_model = opts.engine_model,
            .fallback_model_name = fallback,
            .logo = if (opts.logo.len > 0) logos.byName(opts.logo) else null,
            .logo_at = opts.logo_at,
            .credit_line = opts.credit,
            .multi = opts.multi,
            .prompt = opts.workload.prompt,
            .policies = @splat(opts.workload.policy()),
            .threads_pinned = @splat(opts.workload.threads != null),
            .pending_model = opts.model,
            .ui = .{ .show_output = opts.show_output },
        };
    }

    fn deinit(self: *Session) void {
        self.runner.stop();
        for (self.peers) |*peer| peer.deinit();
        if (self.sock_opt) |s| net.close(s);
        self.sock_opt = null;
        self.selection.deinit();
        // Last: `peers` and `endpoint` may live in it.
        if (self.device_arena) |*owned| owned.deinit();
        self.device_arena = null;
    }

    /// What this session was launched to look for; everything, if it was
    /// launched on typed endpoints alone.
    fn launchDiscovery(self: *const Session) cli.Discovery {
        return self.launch_options.discovery orelse .{};
    }

    fn helloPtr(self: *const Session) *const proto.Hello {
        return @ptrCast(@alignCast(&self.hello_buf));
    }

    /// Hello's model name wins over the local-engine fallback — the
    /// probe knows what file it is actually going to spawn. The slice
    /// points into `hello_buf`, which lives as long as the session.
    fn adoptHelloModelName(self: *Session) void {
        const name = proto.Hello.nameSlice(&self.helloPtr().model_name);
        self.engine.model = if (name.len > 0) name else self.fallback_model_name;
        self.adoptCoreCount(0, self.helloPtr());
    }

    /// Say so, once, when the host-local engine is not a ReleaseFast
    /// build.
    ///
    /// The engine is a supplied binary, and `zzz` defaults to Debug,
    /// so a bare `zig build` leaves exactly the engine this catches at
    /// `zig-out/bin/zzz`. A Debug binary benched against a phone is not
    /// a comparison, and nothing else in the session could tell. Host
    /// only: an Android engine's banner goes to the probe's stderr.
    fn warnDebugEngine(self: *Session) bool {
        if (self.warned_build_mode) return false;
        const mode = self.runner.buildMode() orelse return false;
        self.warned_build_mode = true;
        if (std.mem.eql(u8, mode, "ReleaseFast")) return false;
        self.ui.flashFmt("host engine is a {s} build — rebuild with -Doptimize=ReleaseFast", .{mode});
        return true;
    }

    /// Give peers a moment to finish connecting.
    ///
    /// `--model` plans its sinks from what each device says it can do,
    /// and a peer that has not answered yet is refused — which would
    /// turn a scripted capture into a silent no-op.
    ///
    /// The not-ready state is `sock_opt == null`, not "connected but
    /// silent": `Peer.tryReconnect` publishes the socket only *after*
    /// `connectAndReadHello` has read the whole Hello, so a peer still
    /// dialling has no socket at all. Waiting on the other condition
    /// returned immediately and made this whole function a no-op.
    fn settlePeers(self: *Session) void {
        var waited_ms: usize = 0;
        while (waited_ms < settle_deadline_ms) : (waited_ms += settle_step_ms) {
            var pending = false;
            for (self.peers) |*peer| {
                if (peer.sock_opt == null) {
                    peer.tryReconnect();
                    if (peer.sock_opt == null) pending = true;
                } else if (!peer.have_hello) {
                    _ = pumpPeer(peer, std.posix.POLL.IN);
                    if (!peer.have_hello) pending = true;
                }
            }
            if (!pending) return;
            std.Io.sleep(self.io, .fromMilliseconds(settle_step_ms), .awake) catch return;
        }
    }

    /// Fold every connected peer's reported core count into its
    /// policy. Cheap enough to run on any dirty frame: at most four
    /// peers, each a couple of comparisons.
    fn adoptPeerCoreCounts(self: *Session) void {
        for (self.peers, 0..) |*peer, peer_index| {
            if (!peer.have_hello) continue;
            self.adoptCoreCount(peer_index + 1, peer.helloPtr());
        }
    }

    /// Take the device's own performance-core count as this device's
    /// thread default. Only while the operator has not chosen one, and
    /// only when the probe reports it. Zero means unknown, including
    /// on the synthetic macOS path.
    fn adoptCoreCount(self: *Session, index: usize, hello: *const proto.Hello) void {
        if (index >= self.policies.len) return;
        if (self.threads_pinned[index]) return;
        if (hello.perf_cores == 0) return;
        self.policies[index].threads = hello.perf_cores;
    }

    fn connect(self: *Session) !void {
        const sock = try wire.connectAndReadHello(self.endpoint, &self.hello_buf);
        wire.requestHardwareInfo(sock) catch {};
        self.sock_opt = sock;
        self.last_heard_ns = time_compat.nanoTimestamp();
        self.adoptHelloModelName();
    }

    /// Mark the probe as disconnected and arm the next reconnect
    /// attempt. Idempotent on `sock_opt` already being null.
    fn scheduleReconnect(self: *Session) void {
        if (self.sock_opt) |s| net.close(s);
        self.sock_opt = null;
        self.read_pos = 0;
        if (!self.runner.isRunning() and self.engine.progress.isRunning()) self.engine.progress.markFailed();
        self.engine.progress.connectionLost();
        self.ui.setStatus("probe disconnected — reconnecting...");
        self.next_retry_at_ns = time_compat.nanoTimestamp() +
            @as(i128, self.backoff_ms) * std.time.ns_per_ms;
        self.backoff_ms = @min(self.backoff_ms * 2, wire.reconnect_max_ms);
    }

    /// Retry the primary connection if the backoff window has elapsed.
    /// Returns true when something render-visible changed.
    fn tryReconnect(self: *Session) bool {
        if (self.sock_opt != null) return false;
        const now_ns = time_compat.nanoTimestamp();
        if (now_ns < self.next_retry_at_ns) return false;

        if (wire.connectAndReadHello(self.endpoint, &self.hello_buf)) |fd| {
            wire.requestHardwareInfo(fd) catch {};
            self.sock_opt = fd;
            self.last_heard_ns = time_compat.nanoTimestamp();
            self.backoff_ms = wire.reconnect_min_ms;
            self.ui.clearStatus();
            self.ui.flash("probe reconnected");
            self.read_pos = 0;
            self.hardware_info = .{};
            self.have_hardware_info = false;
            self.adoptHelloModelName();
            return true;
        } else |_| {
            self.next_retry_at_ns = now_ns + @as(i128, self.backoff_ms) * std.time.ns_per_ms;
            self.backoff_ms = @min(self.backoff_ms * 2, wire.reconnect_max_ms);
            return false;
        }
    }

    /// Fold one wire frame from the primary probe into session state.
    fn applyFrame(self: *Session, frame: wire.Frame) void {
        switch (frame) {
            .none, .desync => {},
            .hello => |hello| {
                const bytes: *const [@sizeOf(proto.Hello)]u8 = @ptrCast(&hello);
                @memcpy(&self.hello_buf, bytes);
                self.adoptHelloModelName();
            },
            .telemetry => |t| {
                self.current = t;
                self.sampleLanes();
            },
            .hardware_info => |hw| {
                self.hardware_info = hw;
                self.have_hardware_info = true;
            },
            // Probe-side engine spawn: the bench reads tok/s from the
            // probe's forwarded EngineReport stream instead of running
            // the engine itself. Same history the local-engine path
            // drives, different source.
            .engine_report => |rep| self.applyEngineReport(rep),
            .token_text => |chunk| {
                if (!self.engine.progress.abandoned) _ = self.output.push(chunk);
            },
        }
    }

    /// Append one column to each hero lane.
    ///
    /// Driven by telemetry arrivals and nothing else, which is what
    /// puts the two lanes on a shared time axis: the probe ticks at a
    /// fixed rate, so column N means the same instant in both, and a
    /// spike in load can be read directly against the throughput above
    /// it. Sampling each lane on its own source's arrival instead
    /// would scroll them at different speeds — engine reports come
    /// three times faster than telemetry on a quick host.
    ///
    /// Both lanes are pushed every tick even when a lane has nothing
    /// to say. A zero draws as an empty column, which is the honest
    /// reading of "no run in progress", and it keeps the two rings the
    /// same length; skipping the push would slide them out of step and
    /// silently break the alignment the layout promises.
    ///
    /// The corollary is that both lanes freeze while the probe is
    /// disconnected, even though a host-local engine may still be
    /// reporting and still moving the headline figure. That is
    /// deliberate: without telemetry there is no clock to place those
    /// samples on, and appending them anyway would put the two lanes
    /// at different instants for the same column — the one property
    /// the layout exists to guarantee. The title bar says
    /// `reconnecting` throughout, which is the honest account of why
    /// the chart is not moving.
    fn sampleLanes(self: *Session) void {
        // What the run reports, not `engine.tok_s`: until a run replaces it,
        // that may be a rate typed with `--engine`.
        const progress = &self.engine.progress;
        self.tok_lane.push(if (progress.isRunning()) progress.decode_tok_s else 0);
        const util = self.current.cpu_util_pct[0];
        self.prime_lane.push(if (std.math.isFinite(util)) util else 0);
    }

    fn applyEngineReport(self: *Session, rep: proto.EngineReport) void {
        // Not the run on screen if the operator abandoned the one this
        // device is still finishing — see `Progress.take`.
        if (!self.engine.progress.take(rep)) return;
        const rate = self.engine.progress.decode_tok_s;
        if (self.multi == .race and engine_mod.validTokS(rate)) self.race_tok_series.push(rate);
        if (engine_mod.validTokS(rate) or rep.phase == engine_mod.phase_done) {
            self.engine.tok_s = rate;
        }
        if (rep.phase == engine_mod.phase_done) self.noteRunFinished(rate);
    }

    /// Settle engine state after a host-local run ends without a
    /// phase=2 report — the user pressed `r` again, or the child died.
    ///
    /// `Runner.stop()` only clears the child; `engine.progress` keeps
    /// its last mid-run values, so `isRunning()` stays true. The title
    /// bar then reads `decoding` forever, and — since the decode lane
    /// samples the run's rate on every telemetry tick — the chart goes
    /// on extending a flat line at the final rate with no engine
    /// behind it.
    /// The host-local engine went away without a final report — it
    /// crashed, failed to load a model, or the user pressed `r` to
    /// stop it. Whatever the cause, the run produced no result.
    ///
    /// This used to force `phase_done`, which was enough while the
    /// dashboard only asked "running or not". Once the header started
    /// saying `✓ complete` and the hero captioning `RUN AVERAGE`, that
    /// same forcing dressed a killed run's last partial running
    /// average as the finished figure.
    fn noteLocalRunStopped(self: *Session) void {
        if (!self.engine.progress.isRunning()) return;
        self.engine.progress.markFailed();
        self.ui.last_done_ns = time_compat.nanoTimestamp();
    }

    fn noteRunFinished(self: *Session, tok_s: f32) void {
        self.ui.last_done_ns = time_compat.nanoTimestamp();
        if (self.multi == .race) {
            self.noteComparisonProgress();
            return;
        }
        // Neither lane is touched: the run's columns stay on screen
        // and scroll off the left over the following seconds while
        // load keeps ticking below them. Clearing a lane here — or
        // swapping the panel to a different series — is what made the
        // chart jump at the end of every run.
        if (self.engine.progress.state() == .complete) {
            self.ui.flashFmt("engine done — {d:.2} tok/s", .{tok_s});
        } else {
            self.ui.flash("engine finished without a result");
        }
    }

    /// Counted against the devices that took the run, not the devices
    /// on screen. `r` skips a device whose probe is stale, has no
    /// engine, or is not connected yet, and that device stays
    /// `never_ran`; measured against every column, a comparison with
    /// one such device read `waiting for remaining devices` for good.
    fn noteComparisonProgress(self: *Session) void {
        var started: usize = 0;
        var finished: usize = 0;
        var failed: usize = 0;
        for (0..self.peers.len + 1) |index| {
            switch (self.progressFor(index).state()) {
                .never_ran => continue,
                .running => {},
                .complete => finished += 1,
                .failed => {
                    finished += 1;
                    failed += 1;
                },
            }
            started += 1;
        }
        const idle = self.peers.len + 1 - started;
        if (failed > 0) {
            self.ui.flashFmt("{d}/{d} finished · {d} failed", .{ finished, started, failed });
        } else if (finished < started) {
            self.ui.flashFmt("{d}/{d} finished · waiting for remaining devices", .{ finished, started });
        } else if (idle > 0) {
            self.ui.flashFmt("comparison complete · {d} of {d} devices ran", .{ started, started + idle });
        } else {
            self.ui.flashFmt("comparison complete · {d} devices", .{started});
        }
    }

    /// Clear per-run state so the visual fresh start lines up with the
    /// first inbound report.
    ///
    /// Per device, and only for devices that are not mid-run. A probe
    /// treats a RunRequest during an active run as a no-op, so `r`
    /// pressed twice must not wipe that device's output and progress:
    /// the stream keeps arriving with its sequence intact, and a reset
    /// here made the panel go blank and then flag a false gap when the
    /// next chunk's seq was no longer the zero a fresh run expects.
    fn resetRun(self: *Session) void {
        self.report_pos = 0;
        if (!self.engine.progress.isRunning()) {
            self.engine.tok_s = 0;
            self.engine.progress.reset();
            self.race_tok_series = .{};
            self.output.reset();
        }
        for (self.peers) |*p| {
            if (!p.engine_progress.isRunning()) p.resetRun();
        }
    }

    /// Draws the sync screen on demand. Owns nothing but the spinner
    /// position, so a phase that reports no measurable progress still
    /// visibly moves between frames.
    const SyncPainter = struct {
        tick: usize = 0,

        fn reporter(self: *SyncPainter) model_sync.Reporter {
            return .{ .ctx = self, .paint = paintErased };
        }

        fn paintErased(ctx: *anyopaque, status: model_sync.Status) void {
            const self: *SyncPainter = @ptrCast(@alignCast(ctx));
            self.paint(status);
        }

        fn paint(self: *SyncPainter, status: model_sync.Status) void {
            // Zig's build runner reserves a test's stdout for its protocol.
            if (builtin.is_test) return;
            self.tick += 1;
            var shown = status;
            shown.tick = self.tick;
            // A frame that cannot be drawn must not abort a sync that
            // is already uploading; the flash reports the outcome.
            picker_screen.renderSync(shown) catch {};
        }
    };

    /// One place a selected model can land. `socket` is the connection
    /// to configure, or null for the host-local runner in a session
    /// that has no discovery metadata to attach it to.
    const Sink = struct { target: model_sync.Target, socket: ?usize };

    const SinkPlan = struct {
        sinks: [model_sync.max_targets]Sink = undefined,
        len: usize = 0,
        /// Set instead of any sinks: what to tell the operator, in the
        /// terms of the thing they would have to fix.
        refusal: ?[]const u8 = null,
    };

    /// Where a selection would go, or why it cannot go anywhere.
    /// Some targets can be handed a model and some cannot. Pushing to
    /// the subset that can would leave the rest benching something
    /// else, which is worse than refusing.
    fn mixesModelSupport(targets: []const model_sync.Target) bool {
        var known: usize = 0;
        for (targets) |target| {
            if (target.kind != .unsupported) known += 1;
        }
        return known > 0 and known < targets.len;
    }

    fn planSinks(self: *const Session) SinkPlan {
        var plan: SinkPlan = .{};
        for (self.model_targets, 0..) |target, index| {
            if (target.kind == .unsupported) continue;
            if (!self.canSelectFor(target, index)) {
                plan.refusal = switch (target.kind) {
                    .android, .ssh => "model picker unavailable: update/reconnect this probe first",
                    .host => engine_mod.setup_hint,
                    .unsupported => unreachable,
                };
                return plan;
            }
            plan.sinks[plan.len] = .{ .target = target, .socket = index };
            plan.len += 1;
        }
        if (mixesModelSupport(self.model_targets)) {
            plan.refusal = "model picker unavailable: a manual or iOS target is in this session";
            return plan;
        }
        if (plan.len > 0) return plan;
        // An SSH primary is another machine. A model put on this Mac's
        // runner would be benchmarked here and shown as that device.
        if (ssh_transport.isSsh(self.endpoint)) {
            plan.refusal = ssh_model_refusal;
            return plan;
        }
        // No discovery metadata at all — a manual endpoint session
        // (`zzzbench tcp:7779`). The host-local runner is still a real
        // place to put a model, and it is exactly what `r` falls back
        // to, so the picker has to be able to configure it.
        if (self.engine_bin.len > 0) {
            plan.sinks[0] = .{ .target = .{ .kind = .host }, .socket = null };
            plan.len = 1;
            return plan;
        }
        plan.refusal = engine_mod.setup_hint;
        return plan;
    }

    /// Open the run-params grid. Nothing is pushed and no probe is
    /// restarted — the numbers ride the next `r` in its `RunSpec`.
    fn editParams(self: *Session) void {
        if (self.isAnyRunning()) {
            self.ui.flash("finish the current benchmark before changing params");
            return;
        }
        const count = @min(self.peers.len + 1, self.policies.len);
        var label_buf: [model_sync.max_targets][]const u8 = undefined;
        for (0..count) |index| label_buf[index] = self.deviceLabel(index);

        var managed_buf: [model_sync.max_targets]bool = undefined;
        for (0..count) |index| managed_buf[index] = self.policyManaged(index);

        var edited: [model_sync.max_targets]RunPolicy = self.policies;
        const applied = params_editor.interactive(
            label_buf[0..count],
            edited[0..count],
            managed_buf[0..count],
        ) catch |err| {
            self.ui.flashFmt("params editor failed: {s}", .{@errorName(err)});
            return;
        };
        if (!applied) {
            self.ui.flash("params unchanged");
            return;
        }
        // Pin only the thread counts the operator actually moved.
        // Pinning all of them would mean that opening `p` to nudge a
        // token count freezes every device at whatever placeholder was
        // on screen — including a peer still connecting, whose real
        // core count would then never be adopted and which would run
        // the next `r` at the default 4.
        for (self.policies[0..count], edited[0..count], 0..) |before, after, index| {
            if (before.threads != after.threads) self.threads_pinned[index] = true;
        }
        var changed = false;
        for (self.policies[0..count], edited[0..count]) |before, after| {
            if (!before.eql(after)) changed = true;
        }
        self.policies = edited;
        if (changed) {
            // The numbers on screen were produced by the old settings.
            // Leaving them beside the new ones would attribute a
            // finished run to a policy it never ran under — which is
            // the whole failure the policy display exists to prevent.
            self.resetRun();
        }
        self.ui.flash("run params updated — press r");
    }

    /// What to call device `index` in the params grid: the name its
    /// probe reported, falling back to the peer's label and then its
    /// endpoint, so a column is never blank.
    fn deviceLabel(self: *const Session, index: usize) []const u8 {
        if (self.helloFor(index)) |hello| {
            const name = proto.Hello.nameSlice(&hello.device_name);
            if (name.len > 0) return name;
        }
        if (index == 0) return "primary";
        const peer = &self.peers[index - 1];
        return if (peer.label.len > 0) peer.label else peer.endpoint;
    }

    /// The host of a device whose SSH login (`ssh_login`) has ended: its
    /// master left with a network drop or a reboot, and the device cannot
    /// reconnect until someone types the password again.
    fn endedLogin(self: *const Session) ?[]const u8 {
        for (0..self.peers.len + 1) |index| {
            const endpoint = if (index == 0) self.endpoint else self.peers[index - 1].endpoint;
            const ep = ssh_transport.parse(endpoint) catch continue;
            if (ssh_login.state(ep.host) == .gone) return ep.host;
        }
        return null;
    }

    /// Say, every few seconds while it lasts, that a login has ended and
    /// how to renew it. True when the frame changed.
    fn remindLogin(self: *Session) bool {
        const now_ns = time_compat.nanoTimestamp();
        if (now_ns < self.login_reminder_at_ns) return false;
        const host = self.endedLogin() orelse return false;
        self.ui.flashFmt("{s}: the SSH login ended — press l to log in again", .{host});
        self.login_reminder_at_ns = now_ns + 8 * std.time.ns_per_s;
        return true;
    }

    /// `l`: log in again to each SSH host whose login has ended, and
    /// reconnect its devices at once rather than at their next backoff.
    fn loginAgain(self: *Session) void {
        if (self.endedLogin() == null) {
            self.ui.flash("no SSH login to renew");
            return;
        }
        for (0..self.peers.len + 1) |index| {
            const endpoint = if (index == 0) self.endpoint else self.peers[index - 1].endpoint;
            const ep = ssh_transport.parse(endpoint) catch continue;
            if (ssh_login.state(ep.host) != .gone) continue;
            ssh_login.ensure(self.allocator, self.io, ep.host, ep.host, "") catch |err| {
                self.ui.flashFmt("{s}: login {s}", .{ ep.host, if (err == error.SshLoginCancelled) "cancelled" else "failed" });
                continue;
            };
            if (index == 0) {
                self.next_retry_at_ns = 0;
                self.backoff_ms = wire.reconnect_min_ms;
            } else {
                self.peers[index - 1].next_retry_at_ns = 0;
                self.peers[index - 1].backoff_ms = wire.reconnect_min_ms;
            }
        }
        self.login_reminder_at_ns = 0;
    }

    fn openComparison(self: *Session) void {
        if (self.isAnyRunning()) {
            self.ui.flash("finish the current benchmark before changing devices");
            return;
        }
        self.chooseComparisonDevices() catch |err| {
            if (err == error.SelectionCancelled) {
                self.ui.flash("device selection cancelled");
            } else if (err == error.IncompatibleProbeRunning) {
                // The pid and kill command went to stderr, which this
                // screen has already drawn over, so the flash has to
                // carry the way out on its own.
                self.ui.flash(if (self.launchDiscovery().replace_probe)
                    "another probe still holds the Android port — stop it on the device and retry"
                else
                    "another workspace's probe holds the Android port — relaunch with --replace-probe to stop it");
            } else if (host_probe.flash(err)) |message| {
                // This Mac's probe: the same, for the processes and the
                // log that went to stderr.
                self.ui.flash(message);
            } else {
                self.ui.flashFmt("device comparison setup failed: {s}", .{@errorName(err)});
            }
        };
    }

    fn isAnyRunning(self: *Session) bool {
        if (self.runner.isRunning() or self.engine.progress.isRunning()) return true;
        for (self.peers) |*peer| if (peer.engine_progress.isRunning()) return true;
        return false;
    }

    fn chooseComparisonDevices(self: *Session) !void {
        try device_picker.searching();
        // The candidate lists are needed until the selection is
        // installed or cancelled, and no longer.
        var scratch_state = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const current = try self.currentDevices(scratch);
        // The platforms this session was launched to look at. Devices
        // already on screen are merged in ahead of the scan, so the
        // filter narrows what can be added, never what is kept.
        const filter = discovery_setup.catalogFilter(self.launchDiscovery().platform);
        const ssh_hosts = try ssh_discovery.configuredHosts(self.allocator, scratch, self.io, self.home, self.config_home);
        const config_hosts = try ssh_config.hosts(self.allocator, scratch, self.io, self.home, self.config_home, ssh_hosts);
        const discovered = try catalog.scan(self.allocator, scratch, self.io, filter, ssh_hosts, config_hosts);
        const candidates = try device_comparison.merge(scratch, current, discovered.candidates);
        var initial: device_picker.Selection = .{};
        for (0..current.len) |index| try initial.append(index);
        var checks = try ssh_checks.Checks.init(self.allocator, scratch, self.io, candidates);
        // Before `scratch` goes: no check may outlive the rows it reports into.
        defer checks.finish(candidates);
        const picked = try device_picker.compare(scratch, candidates, initial, .{ .checks = &checks, .notice = discovered.unlisted.notice() });
        checks.finish(candidates);
        const selected = device_comparison.hostFirst(candidates, picked);
        try self.installComparisonDevices(current, candidates, selected);
    }

    fn currentDevices(self: *const Session, arena: std.mem.Allocator) ![]device.Candidate {
        const current = try arena.alloc(device.Candidate, self.peers.len + 1);
        for (current, 0..) |*candidate, index| {
            const target = self.targetFor(index);
            const endpoint = if (index == 0) self.endpoint else self.peers[index - 1].endpoint;
            const hello = self.helloFor(index);
            const platform: device.Platform = if (target.kind == .android)
                .android
            else if (hello != null and wire.isIosProbe(hello.?))
                .ios
            else if (hello) |h| switch (wire.probePlatform(h)) {
                .android => .android,
                .linux => .linux,
                .darwin, .unknown => .host,
            } else if (ssh_transport.isSsh(endpoint))
                // Still an SSH host while it reconnects: classified as this
                // Mac, it would no longer match its discovered row, and the
                // picker would offer the same machine twice.
                .linux
            else
                .host;
            const local_runner = target.kind == .host or (index == 0 and hello != null and
                wire.isMacProbe(hello.?) and self.engine_bin.len > 0 and isLocalEndpoint(endpoint));
            candidate.* = .{
                .platform = platform,
                .id = if (local_runner) "localhost" else if (target.id.len > 0) target.id else deviceId(endpoint),
                // Hello labels point into buffers replaced at the transition.
                .name = try arena.dupe(u8, self.deviceLabel(index)),
                .soc = if (hello) |h| try arena.dupe(u8, proto.Hello.nameSlice(&h.soc_name)) else "",
                .transport = if (local_runner)
                    "local"
                else if (target.kind == .android)
                    "adb"
                else if (ssh_transport.isSsh(endpoint))
                    "ssh"
                else
                    "manual",
                .endpoint = endpoint,
                .probe_state = if (hello != null) .live else .unknown,
            };
        }
        return current;
    }

    /// A device with no target id is known by its endpoint, except an SSH
    /// endpoint, which is known as `ssh:HOST` — the id discovery gives the
    /// same machine — so the two stay one row.
    fn deviceId(endpoint: []const u8) []const u8 {
        if (ssh_transport.isSsh(endpoint)) {
            if (ssh_transport.parse(endpoint)) |ep| return endpoint[0 .. ssh_transport.prefix.len + ep.host.len] else |_| {}
        }
        return endpoint;
    }

    fn targetFor(self: *const Session, index: usize) model_sync.Target {
        return if (index < self.model_targets.len) self.model_targets[index] else .{ .kind = .unsupported };
    }

    /// Everything `replaceDevices` needs, allocated out of one arena so
    /// the whole set can be released together.
    const DeviceSet = struct {
        endpoint: []const u8 = "",
        peers: []Peer,
        targets: []model_sync.Target,
        /// A kept device's model path, still owned by the session's
        /// `selection`: unlike the rest, that goes on to the next session.
        paths: [model_sync.max_targets][]const u8 = @splat(""),
        policies: [model_sync.max_targets]RunPolicy,
        pinned: [model_sync.max_targets]bool,
    };

    fn installComparisonDevices(
        self: *Session,
        current: []const device.Candidate,
        candidates: []const device.Candidate,
        selected: device_picker.Selection,
    ) !void {
        // Each device set gets an arena of its own, released when the
        // next one replaces it. Out of the process arena, every change
        // of devices left the last peer array behind for good.
        var owned = std.heap.ArenaAllocator.init(self.allocator);
        // Prepare additions before closing live connections. Cancel or setup
        // failure leaves the original dashboard and its model intact.
        const set = self.prepareDeviceSet(owned.allocator(), current, candidates, selected) catch |err| {
            owned.deinit();
            return err;
        };
        // The selected model has to reach every device, and `planSinks`
        // will refuse this set. Finding that out after the swap traded
        // a working session for one where `r` and `m` both repeat the
        // refusal, with no way out but removing the device again.
        if (self.selection.current() != null and mixesModelSupport(set.targets)) {
            owned.deinit();
            self.ui.flash("devices unchanged — a manual or iOS device cannot take the selected model");
            return;
        }
        self.replaceDevices(set.endpoint, set.peers, set.targets, set.paths, set.policies, set.pinned);
        // The session is running on `set` now, so it owns the arena —
        // no error below this line may release it.
        self.device_arena = owned;
        self.connect() catch {
            self.scheduleReconnect();
            return;
        };
        self.settlePeers();
        self.adoptPeerCoreCounts();
        if (self.selection.current()) |model| {
            const plan = self.planSinks();
            if (plan.refusal) |why| {
                self.ui.flash(why);
                return;
            }
            var painter: SyncPainter = .{};
            try self.applyModel(plan, model, &painter);
        }
        self.ui.flash("split view ready — r runs all selected devices");
    }

    /// A device already in the comparison keeps its endpoint — unless it
    /// is an Android one that has dropped off. After a replug its `adb
    /// forward` is gone, discovery folds the phone back into this same
    /// row, and the old endpoint is a dead port: reselecting the phone
    /// then retried it for the rest of the session, with no gesture left
    /// that could repair it. Its settings are kept either way.
    fn needsPreparing(self: *const Session, index: usize) bool {
        if (self.socketFor(index) != null) return false;
        const target = self.targetFor(index);
        // So does an SSH host that setup staged, found by discovery or
        // typed as `ssh:HOST` (its target names it `ssh:HOST`): a staged
        // directory removed or damaged since would otherwise be
        // reconnected to forever. A typed `ssh:HOST:DIR` names its own
        // directory and is only reconnected.
        return target.kind == .android or std.mem.startsWith(u8, target.id, ssh_transport.prefix);
    }

    fn prepareDeviceSet(
        self: *Session,
        arena: std.mem.Allocator,
        current: []const device.Candidate,
        candidates: []const device.Candidate,
        selected: device_picker.Selection,
    ) !DeviceSet {
        // A device new to the comparison shares its token counts and
        // kernel, so the columns stay comparable — but not the primary's
        // thread count. That is the primary's own core count, or the
        // operator's choice for it, and seeding a phone with it (pinned,
        // if the Mac's was edited) kept the phone from ever adopting its
        // own: a four-core device benched at t12 under a label saying
        // someone had asked for that. Only `--threads` pins everything.
        var seed = self.policyFor(0);
        seed.threads = self.launch_options.workload.policy().threads;
        var set: DeviceSet = .{
            .peers = try arena.alloc(Peer, selected.len - 1),
            .targets = try arena.alloc(model_sync.Target, selected.len),
            .policies = @splat(seed),
            .pinned = @splat(self.launch_options.workload.threads != null),
        };
        var bootstrapped: usize = 0;
        for (selected.indices[0..selected.len], 0..) |choice, index| {
            const candidate = candidates[choice];
            const previous = device_comparison.find(current, candidate);
            const kept = if (previous) |old| !self.needsPreparing(old) else false;
            if (!kept) try device_picker.preparing(candidate.name);
            const prepared: discovery_setup.Target = if (kept) .{
                .label = candidate.name,
                .endpoint = candidate.endpoint,
                .model = if (std.mem.eql(u8, candidate.id, "localhost"))
                    .{ .kind = .host, .id = "localhost" }
                else
                    self.targetFor(previous.?),
            } else try discovery_setup.prepareCandidate(
                self.allocator,
                arena,
                self.io,
                self.workspace_path,
                candidate,
                &bootstrapped,
                // The dashboard owns the terminal, so there is no prompt
                // to ask a foreign probe's question in.
                if (self.launchDiscovery().replace_probe) .replace else .refuse,
            );
            // Copied, not borrowed: `candidate` lives in the caller's
            // scratch arena, and a kept device's strings in the set
            // this one is about to replace.
            set.targets[index] = .{ .kind = prepared.model.kind, .id = try arena.dupe(u8, prepared.model.id) };
            const label = try arena.dupe(u8, prepared.label);
            const endpoint = try arena.dupe(u8, prepared.endpoint);
            if (index == 0) set.endpoint = endpoint else set.peers[index - 1] = .{ .label = label, .endpoint = endpoint };
            if (previous) |old| {
                set.paths[index] = self.model_paths[old];
                set.policies[index] = self.policies[old];
                set.pinned[index] = self.threads_pinned[old];
            }
        }
        return set;
    }

    fn replaceDevices(
        self: *Session,
        endpoint: []const u8,
        peers: []Peer,
        targets: []const model_sync.Target,
        paths: [model_sync.max_targets][]const u8,
        policies: [model_sync.max_targets]RunPolicy,
        pinned: [model_sync.max_targets]bool,
    ) void {
        var options = self.launch_options;
        options.endpoint = endpoint;
        options.model = "";
        options.engine_bin = self.engine_bin;
        options.engine_model = if (targets[0].kind == .host) self.engine_model else "";
        options.workload.prompt = self.prompt;
        options.show_output = self.ui.show_output;
        options.multi = .race;
        const launch_model = self.launch_options.engine_model;
        // `paths` and `engine_model` may point into the selection, so it is
        // moved past `deinit` rather than copied.
        const selection = self.selection.take();
        // No live object is copied: close the old sockets and construct fresh
        // state in place, then connect only after its buffers are stable.
        self.deinit();
        self.* = Session.init(options, peers, targets, self.allocator, self.io, self.workspace_path, self.cache_root, self.environ);
        self.model_paths = paths;
        self.policies = policies;
        self.threads_pinned = pinned;
        self.selection = selection;
        self.model_sync_required = selection.current() != null;
        // The launch options outlast a selection: they name only what `main`
        // owns.
        self.launch_options.engine_model = launch_model;
    }

    /// True only after every target has accepted the selection. A run
    /// requested through the picker must not continue on cancel or failure.
    fn selectModel(self: *Session) bool {
        return self.selectModelWith(model_picker.interactive);
    }

    // As with `startRunWithPicker`, the terminal stays at the boundary.
    fn selectModelWith(self: *Session, comptime pick: fn ([]const model_catalog.Model) anyerror!usize) bool {
        if (self.isAnyRunning()) {
            self.ui.flash("finish the current benchmark before changing model");
            return false;
        }
        const plan = self.planSinks();
        if (plan.refusal) |why| {
            self.ui.flash(why);
            return false;
        }

        // Scanning maps and parses every GGUF header under three
        // roots; on a full Hugging Face cache that is long enough to
        // read as a hang if the dashboard just sits there.
        var painter: SyncPainter = .{};
        painter.paint(.{ .phase = .scanning });
        // The catalogue goes when this attempt ends, however it ends:
        // `applyModel` copies the one model that is kept.
        var catalogue: std.heap.ArenaAllocator = .init(self.allocator);
        defer catalogue.deinit();
        const models = model_catalog.scan(self.allocator, catalogue.allocator(), self.io, .{
            .workspace_path = self.workspace_path,
            .home = self.home,
            .config_home = self.config_home,
        }) catch |err| {
            var reason_buf: [128]u8 = undefined;
            self.ui.flashFmt("model scan failed: {s}", .{model_catalog.describeError(&reason_buf, err)});
            return false;
        };
        if (models.len == 0) {
            self.ui.flash("no models found — run `zzzbench models`");
            return false;
        }
        const selected = pick(models) catch |err| {
            if (err == error.SelectionCancelled) {
                self.ui.flash("model selection cancelled");
            } else {
                self.ui.flashFmt("model picker failed: {s}", .{@errorName(err)});
            }
            return false;
        };
        // The picker is interactive, so a failure here is a flash and
        // a return to the dashboard — unlike `--model`, which aborts.
        self.applyModel(plan, models[selected], &painter) catch return false;
        return true;
    }

    /// Select a model by name or path, without the picker.
    ///
    /// Same scan, same sink plan, same upload path `m` uses — the only
    /// difference is where the choice comes from. This makes scripted
    /// runs deterministic: encoding the choice as `j`/`j`/`enter` would
    /// depend on whatever happens to be in the operator's model cache
    /// that day.
    /// Errors are returned, not flashed: `--model` is the scripted
    /// path, and a capture that could not apply the model it was told
    /// to must not carry on. A probe that already advertises a
    /// `Hello.model_name` would otherwise run *that* model on the next
    /// `r`, so the launch line would name one model while the GIF
    /// measured another — the exact failure `--model` exists to
    /// remove.
    fn selectModelNamed(self: *Session, wanted: []const u8) !void {
        const plan = self.planSinks();
        if (plan.refusal) |why| {
            self.ui.flash(why);
            try tty.diagLine("zzzbench: --model {s}: {s}\n", .{ wanted, why });
            return error.ModelSelectionUnavailable;
        }
        var painter: SyncPainter = .{};
        painter.paint(.{ .phase = .scanning });
        // The catalogue goes when this attempt ends, however it ends:
        // `applyModel` copies the one model that is kept.
        var catalogue: std.heap.ArenaAllocator = .init(self.allocator);
        defer catalogue.deinit();
        const models = model_catalog.scan(self.allocator, catalogue.allocator(), self.io, .{
            .workspace_path = self.workspace_path,
            .home = self.home,
            .config_home = self.config_home,
        }) catch |err| {
            var reason_buf: [128]u8 = undefined;
            const reason = model_catalog.describeError(&reason_buf, err);
            self.ui.flashFmt("model scan failed: {s}", .{reason});
            try tty.diagLine("zzzbench: model scan failed: {s}\n", .{reason});
            return error.ModelScanFailed;
        };
        // A path first, resolved on both sides, so an ordinary relative
        // path works and a symlink and its target are one answer.
        const model = switch (try model_catalog.select(self.allocator, self.io, std.Io.Dir.cwd(), models, wanted)) {
            .found => |found| found,
            .ambiguous => {
                self.ui.flashFmt("'{s}' matches more than one model", .{wanted});
                try tty.diagLine("zzzbench: --model '{s}' matches more than one model:\n", .{wanted});
                // Streamed rather than through diagLine's fixed buffer, so
                // a path of any length is listed whole and the refusal
                // keeps its exit status.
                var stderr_buf: [1024]u8 = undefined;
                var stderr = std.Io.File.stderr().writerStreaming(self.io, &stderr_buf);
                model_catalog.writeCandidates(&stderr.interface, models, wanted) catch {};
                stderr.interface.flush() catch {};
                return error.ModelAmbiguous;
            },
            .none => {
                self.ui.flashFmt("no model matches '{s}'", .{wanted});
                try tty.diagLine(
                    "zzzbench: --model '{s}' matched no model.\n" ++
                        "  `zzzbench models` lists them.\n",
                    .{wanted},
                );
                return error.ModelNotFound;
            },
        };
        try self.applyModel(plan, model, &painter);
    }

    /// Put `choice` on every device in `plan` and run it from now on. It is
    /// copied first, so it may come from a catalogue the caller frees or be
    /// `selection.current()`; the caller must not use it after.
    fn applyModel(
        self: *Session,
        plan: SinkPlan,
        choice: model_catalog.Model,
        painter: *SyncPainter,
    ) !void {
        if (choice.unavailableReason()) |reason| {
            self.ui.flashFmt("{s}: {s}", .{ choice.name, reason });
            try tty.diagLine("zzzbench: {s}: {s}\n", .{ choice.name, reason });
            return error.UnsupportedDecodeModel;
        }
        const requested = self.selection.request(self.allocator, choice) catch |err| return self.syncFailed(err);
        const model = requested.model;
        // Keep the requested choice across a partial sync failure. Until all
        // devices accept it, r retries this selection instead of racing a
        // mixture of the old and new models.
        self.model_sync_required = true;
        var targets: [model_sync.max_targets]model_sync.Target = undefined;
        for (plan.sinks[0..plan.len], 0..) |sink, i| targets[i] = self.syncTarget(sink);
        requested.prepared = model_sync.prepare(
            self.allocator,
            requested.arena.allocator(),
            self.io,
            self.workspace_path,
            self.cache_root,
            targets[0..plan.len],
            model,
            painter.reporter(),
        ) catch |err| return self.syncFailed(err);

        painter.paint(.{ .phase = .pointing, .model = model.name });
        self.adoptSelection(plan);
        for (plan.sinks[0..plan.len]) |sink| {
            if (sink.target.kind == .host) continue;
            const socket = sink.socket.?;
            self.configureRemote(socket, self.model_paths[socket]) catch |err| {
                self.ui.flashFmt("model select failed: {s}", .{@errorName(err)});
                try tty.diagLine("zzzbench: model select failed: {s}\n", .{@errorName(err)});
                return error.ModelSelectFailed;
            };
        }
        self.model_sync_required = false;
        self.ui.flashFmt("model selected: {s}", .{model.name});
    }

    fn syncFailed(self: *Session, err: anyerror) anyerror {
        self.ui.flashFmt("model sync failed: {s}", .{@errorName(err)});
        try tty.diagLine("zzzbench: model sync failed: {s}\n", .{@errorName(err)});
        return error.ModelSyncFailed;
    }

    /// Point every field that names a model at the requested one, which every
    /// device in `plan` has, and only then free the one it replaces. Nothing
    /// here can fail, so the session is never left between the two.
    ///
    /// No field is missed. Every path is reset, and the fields a host sink
    /// sets borrow from a selection only while the host is one of the
    /// devices: `replaceDevices`, which can take it out, resets them.
    fn adoptSelection(self: *Session, plan: SinkPlan) void {
        const requested = self.selection.requested.?;
        self.model_paths = @splat("");
        for (plan.sinks[0..plan.len], requested.prepared.paths[0..plan.len]) |sink, path| {
            switch (sink.target.kind) {
                .host => {
                    self.engine_model = path;
                    // The title bar names the *primary*. A host peer
                    // sharing that field would relabel the phone.
                    if (sink.socket == null or sink.socket.? == 0) {
                        self.fallback_model_name = requested.model.name;
                        self.engine.model = requested.model.name;
                    }
                },
                .android, .ssh => self.model_paths[sink.socket.?] = path,
                .unsupported => unreachable,
            }
        }
        if (self.selection.applied) |replaced| std.debug.assert(self.engine_model.ptr != replaced.model.path.ptr);
        self.selection.apply();
    }

    /// What model sync is handed for a sink. An SSH device's models go to
    /// the endpoint it runs from — `DIR/models/`, beside its probe —
    /// whether setup staged it or the operator typed the directory.
    fn syncTarget(self: *const Session, sink: Sink) model_sync.Target {
        if (sink.target.kind != .ssh) return sink.target;
        const index = sink.socket orelse return sink.target;
        const endpoint = if (index == 0) self.endpoint else self.peers[index - 1].endpoint;
        return .{ .kind = .ssh, .id = deviceId(endpoint), .endpoint = endpoint };
    }

    fn canSelectFor(self: *const Session, target: model_sync.Target, index: usize) bool {
        return switch (target.kind) {
            .host => self.engine_bin.len > 0,
            .unsupported => false,
            .android, .ssh => if (self.helloFor(index)) |hello|
                hello.has_engine == 1 and hello.proto_version >= proto.run_spec_min_version
            else
                false,
        };
    }

    fn helloFor(self: *const Session, index: usize) ?*const proto.Hello {
        if (index == 0) {
            if (self.sock_opt == null) return null;
            return self.helloPtr();
        }
        if (index - 1 >= self.peers.len) return null;
        const peer = &self.peers[index - 1];
        if (peer.sock_opt == null or !peer.have_hello) return null;
        return peer.helloPtr();
    }

    fn socketFor(self: *const Session, index: usize) ?std.posix.fd_t {
        if (index == 0) return self.sock_opt;
        if (index - 1 >= self.peers.len) return null;
        return self.peers[index - 1].sock_opt;
    }

    /// The policy for one socket. Indexes past the array fall back to
    /// the primary's, which is also what a manual session with no
    /// discovery metadata gets.
    fn policyFor(self: *const Session, index: usize) RunPolicy {
        return self.policies[@min(index, self.policies.len - 1)];
    }

    /// Whether this device's policy actually reaches it.
    ///
    /// Only the `RunSpec` path carries threads and token counts. A
    /// probe launched by hand with `--engine --model`, and never
    /// pointed at a model through `m`, uses the fixed-size
    /// `RunRequest` — which carries none of them, so the device keeps
    /// its own startup settings. Showing an editable `t8 · 128/60` for
    /// that device would be a number the bench does not control.
    ///
    /// This mirrors `startRun` exactly, and has to: the question it
    /// answers is "will the next `r` use this device's policy", and any
    /// disagreement between the two shows up as a figure on screen that
    /// nothing sent.
    fn policyManaged(self: *const Session, index: usize) bool {
        if (self.remoteTakesPolicy(index)) return true;
        // Everything below is the host-local runner, which reads policy
        // 0 and writes into the primary's state. There is exactly one
        // of it, so a host target sitting at a peer index does not get
        // its own run — `startRun` skips it — and must not advertise a
        // policy it will never use.
        if (index != 0 or self.engine_bin.len == 0 or self.engine_model.len == 0) return false;
        const host_is_primary = self.model_targets.len > 0 and self.model_targets[0].kind == .host;
        return host_is_primary or !self.anyRemoteWillRun();
    }

    /// Whether device `index` would receive a `RunSpec`, which is the
    /// only frame that carries the policy.
    fn remoteTakesPolicy(self: *const Session, index: usize) bool {
        const hello = self.helloFor(index) orelse return false;
        if (hello.has_engine != 1) return false;
        if (hello.proto_version < proto.run_spec_min_version) return false;
        return index < self.model_paths.len and self.model_paths[index].len > 0;
    }

    /// Whether any probe would start on `r`. This is what decides
    /// whether the local runner is the engine path at all — it only
    /// runs as the fallback when nothing remote can.
    fn anyRemoteWillRun(self: *const Session) bool {
        for (0..@min(self.peers.len + 1, self.policies.len)) |index| {
            const hello = self.helloFor(index) orelse continue;
            if (hello.has_engine != 1) continue;
            // Either a model this bench selected, or one the probe was
            // launched with — both make it runnable.
            if (index < self.model_paths.len and self.model_paths[index].len > 0) return true;
            if (proto.Hello.nameSlice(&hello.model_name).len > 0) return true;
        }
        return false;
    }

    /// A selected model remains runnable after the engine unloads its
    /// weights. Use the launch configuration, not resident memory or
    /// the last run's display name, for both the hint and the run action.
    fn hasRunModel(self: *const Session) bool {
        if (self.model_sync_required) return false;
        if (self.multi == .race) {
            for (0..self.peers.len + 1) |index| {
                const local_fallback = index == 0 and self.targetFor(index).kind == .unsupported and !self.anyRemoteWillRun();
                if (self.targetFor(index).kind == .host or local_fallback) {
                    if (self.engine_bin.len == 0 or self.engine_model.len == 0) return false;
                    continue;
                }
                const hello = self.helloFor(index) orelse return false;
                if (hello.has_engine != 1) return false;
                if (self.model_paths[index].len == 0 and proto.Hello.nameSlice(&hello.model_name).len == 0) return false;
            }
            return true;
        }
        return self.anyRemoteWillRun() or
            (self.engine_bin.len > 0 and self.engine_model.len > 0);
    }

    fn configureRemote(self: *Session, index: usize, model_path: []const u8) !void {
        const fd = self.socketFor(index) orelse return error.ProbeDisconnected;
        const policy = self.policyFor(index);
        try wire.sendRunSpec(fd, .{
            .model = model_path,
            .prompt = self.prompt,
            .threads = policy.threads,
            .n_prompt = policy.n_prompt,
            .n_generate = policy.n_generate,
            .kernel = @intFromEnum(policy.kernel),
        });
    }

    const RemoteStart = enum {
        started,
        unavailable,
        needs_model,
        /// The probe does not advertise kernel selection and would run `auto`.
        needs_newer_probe,
        /// The probe uses the fixed-size `RunRequest` path, which carries
        /// no policy — `m` moves it onto `RunSpec`.
        needs_model_for_pin,
        /// Still busy with a run the operator abandoned. It would
        /// ignore this request and keep reporting the old one.
        finishing_abandoned,
    };

    fn startRemote(self: *Session, index: usize, want_text: bool) RemoteStart {
        if (self.progressFor(index).abandoned) return .finishing_abandoned;
        const fd = self.socketFor(index) orelse return .unavailable;
        const hello = self.helloFor(index) orelse return .unavailable;
        if (hello.has_engine != 1) return .unavailable;
        // Re-read the capability from the Hello in hand rather than
        // trusting that a path was cached earlier: this socket may
        // have reconnected to a probe without RunSpec support,
        // which reads the RunSpec magic as a desync and hangs up —
        // while the dashboard counts the run as started.
        const speaks_run_spec = hello.proto_version >= proto.run_spec_min_version;
        if (speaks_run_spec and self.model_paths[index].len > 0) {
            const policy = self.policyFor(index);
            // A version-1 probe reads the kernel byte as reserved and
            // runs `auto` anyway, while the dashboard would label the
            // result with the kernel that was asked for. Refuse the
            // run rather than publish a mislabelled A/B.
            if (policy.kernel != .auto and hello.proto_version < proto.kernel_pin_min_version) {
                return .needs_newer_probe;
            }
            wire.sendRunSpec(fd, .{
                .model = self.model_paths[index],
                .prompt = self.prompt,
                .threads = policy.threads,
                .n_prompt = policy.n_prompt,
                .n_generate = policy.n_generate,
                .kernel = @intFromEnum(policy.kernel),
                .run_now = true,
                .want_text = want_text,
            }) catch return .unavailable;
            self.markRunStarted(index, policy.n_generate);
            return .started;
        }
        // A probe this bench bootstrapped can spawn an engine but was
        // started model-less, and says so by leaving Hello.model_name
        // empty. Sending it a RunRequest would be dropped on the
        // device while the dashboard claimed a run was in flight — so
        // report the real state and let `m` fix it.
        if (proto.Hello.nameSlice(&hello.model_name).len == 0) return .needs_model;
        // `RunRequest` carries no policy at all, so this probe will run
        // its own startup configuration — including `auto`. Accepting a
        // pinned kernel here and then labelling the result with it
        // would publish an A/B that never happened.
        if (self.policyFor(index).kernel != .auto) return .needs_model_for_pin;
        wire.sendRunRequest(fd, want_text) catch return .unavailable;
        self.markRunStarted(index, 0);
        return .started;
    }

    fn markRunStarted(self: *Session, index: usize, tokens_total: u32) void {
        self.progressFor(index).markStarted(tokens_total);
    }

    fn progressFor(self: *Session, index: usize) *engine_mod.Progress {
        return if (index == 0) &self.engine.progress else &self.peers[index - 1].engine_progress;
    }

    const abandon_prompt = "comparison still running — press r again to abandon it";

    /// Give up on a comparison that will not finish on its own.
    ///
    /// The bench cannot stop a probe-spawned engine — that lifecycle is
    /// the device's — so a probe that accepts a run and then never
    /// reports holds `isAnyRunning()` true, and with it run, model,
    /// params and devices, until quit. Abandoning stops the one engine
    /// the bench does own and writes the rest off as failed.
    ///
    /// Written off is not stopped, though. A device that was only slow
    /// is still running the old request, will ignore the next one, and
    /// will go on reporting — so it is quarantined until that run ends
    /// (`Progress.take`), and `r` leaves it out meanwhile. Otherwise
    /// the operator could change the model or the params, press `r`,
    /// and watch the abandoned run's numbers arrive labelled as the new
    /// one's.
    fn abandonRun(self: *Session) void {
        const local_was_running = self.runner.isRunning();
        self.runner.stop();
        var abandoned: usize = 0;
        for (0..self.peers.len + 1) |index| {
            const progress = self.progressFor(index);
            if (!progress.isRunning()) continue;
            // The local engine is dead once `stop` returns; nothing of
            // its run can arrive late, so there is nothing to hold off.
            if (index == 0 and local_was_running) progress.markFailed() else progress.markAbandoned();
            abandoned += 1;
        }
        self.ui.last_done_ns = time_compat.nanoTimestamp();
        self.ui.flashFmt("comparison abandoned · {d} device{s} marked failed", .{
            abandoned,
            if (abandoned == 1) @as([]const u8, "") else "s",
        });
    }

    /// Broadcast a RunRequest to every connected probe that can spawn
    /// an engine, falling back to the host-local binary when none can.
    fn startRun(self: *Session) void {
        self.startRunWithPicker(selectModel);
    }

    // Keep terminal input at the boundary so the complete selection-to-run
    // transition can also be exercised without an interactive terminal.
    fn startRunWithPicker(self: *Session, comptime pick: fn (*Session) bool) void {
        if (self.multi == .race and self.isAnyRunning()) {
            // A comparison is not restarted under the devices still in
            // it. But refusal alone left no way out when one of them
            // never reports, so a second press while the explanation is
            // still on screen is taken as the operator overruling it.
            if (self.ui.isFlashing(abandon_prompt)) self.abandonRun() else self.ui.flash(abandon_prompt);
            return;
        }
        if (!self.hasRunModel()) {
            const plan = self.planSinks();
            if (plan.refusal == null) {
                const chosen = if (self.model_sync_required) self.selection.current() else null;
                if (chosen) |model| {
                    // A device that reconnects after selection still needs
                    // the chosen model; retry that sync before starting.
                    var painter: SyncPainter = .{};
                    self.applyModel(plan, model, &painter) catch return;
                } else if (!pick(self)) return;
            } else {
                self.ui.flash(plan.refusal.?);
                return;
            }
        }
        self.resetRun();

        // Ask for text when the panel is open, or when this bench has a
        // prompt for the engine it might spawn itself. Not always:
        // without a prompt somewhere the engine decodes a random token
        // sequence, and streaming that back is bandwidth spent on noise.
        //
        // The panel being open is the load-bearing half for a device.
        // A probe carries its own `--prompt` — what a phone is asked to
        // generate belongs to the phone's config — so the bench's copy
        // says nothing about whether that probe will produce text.
        const want_text = self.ui.show_output or self.prompt.len > 0;
        var sent_remote: usize = 0;
        var awaiting_model: usize = 0;
        var stale_probe: usize = 0;
        var unpinnable: usize = 0;
        var finishing: usize = 0;
        for (self.model_targets, 0..) |target, index| {
            if (target.kind != .android and target.kind != .ssh) continue;
            switch (self.startRemote(index, want_text)) {
                .started => sent_remote += 1,
                .needs_model => awaiting_model += 1,
                .needs_newer_probe => stale_probe += 1,
                .needs_model_for_pin => unpinnable += 1,
                .finishing_abandoned => finishing += 1,
                .unavailable => {},
            }
        }
        // Include manually configured remote probes, which have no discovery
        // target metadata and therefore cannot participate in model sync.
        if (self.model_targets.len == 0 or self.model_targets[0].kind == .unsupported) {
            switch (self.startRemote(0, want_text)) {
                .started => sent_remote += 1,
                .needs_model => awaiting_model += 1,
                .needs_newer_probe => stale_probe += 1,
                .needs_model_for_pin => unpinnable += 1,
                .finishing_abandoned => finishing += 1,
                .unavailable => {},
            }
        }
        for (self.peers, 0..) |_, peer_index| {
            const target_index = peer_index + 1;
            if (target_index < self.model_targets.len and self.model_targets[target_index].kind != .unsupported) continue;
            switch (self.startRemote(target_index, want_text)) {
                .started => sent_remote += 1,
                .needs_model => awaiting_model += 1,
                .needs_newer_probe => stale_probe += 1,
                .needs_model_for_pin => unpinnable += 1,
                .finishing_abandoned => finishing += 1,
                .unavailable => {},
            }
        }

        // The host-local runner is pumped into `session.engine` and
        // `session.output` — the same state the primary probe writes.
        // So it may only run when the host IS the primary: as a peer
        // its reports would interleave with the phone's headline
        // instead of landing in the Mac's own row.
        const host_is_primary = self.model_targets.len > 0 and self.model_targets[0].kind == .host;
        const host_is_peer = hasHostPeer(self.model_targets);
        // Nor as the fallback while a probe is still finishing an
        // abandoned run: with nothing else started that is the primary,
        // and its reports share the state the runner would write. Nor ever
        // for an SSH primary: that row is another machine, and this Mac's
        // numbers would be shown as its.
        const primary_is_remote = ssh_transport.isSsh(self.endpoint);
        const run_local = host_is_primary or (!primary_is_remote and sent_remote == 0 and finishing == 0);
        var sent_local: usize = 0;
        if (run_local and self.engine_bin.len > 0 and self.engine_model.len > 0) {
            // The local runner is the primary's engine, so it takes
            // the primary's policy.
            const policy = self.policyFor(0);
            self.runner.start(self.engine_bin, self.engine_model, .{
                .prompt = self.prompt,
                .threads = policy.threads,
                .n_prompt = policy.n_prompt,
                .n_generate = policy.n_generate,
                .kernel = if (policy.kernel == .auto) "" else policy.kernel.label(),
            }) catch |e| {
                if (e == error.EngineTierMismatch) {
                    self.ui.flash("engine start failed: this Mac's engine is built for another CPU tier; restart zzzbench for the fix");
                } else {
                    self.ui.flashFmt("engine start failed: {s}", .{@errorName(e)});
                }
                self.engine.progress.markFailed();
                return;
            };
            self.markRunStarted(0, policy.n_generate);
            sent_local = 1;
        }
        const started = sent_remote + sent_local;
        if (started > 0) {
            if (finishing > 0) {
                self.ui.flashFmt("engine running ({d} device{s}) · {d} still finishing an abandoned run", .{
                    started,
                    if (started == 1) @as([]const u8, "") else @as([]const u8, "s"),
                    finishing,
                });
            } else if (host_is_peer and sent_local == 0) {
                self.ui.flashFmt("engine running ({d} device{s}) · this Mac needs its own probe engine", .{
                    started,
                    if (started == 1) @as([]const u8, "") else @as([]const u8, "s"),
                });
            } else {
                self.ui.flashFmt("engine running ({d} device{s})", .{
                    started,
                    if (started == 1) @as([]const u8, "") else @as([]const u8, "s"),
                });
            }
            return;
        }

        if (finishing > 0) {
            self.ui.flashFmt("{d} device{s} still finishing an abandoned run — wait, or remove with c", .{
                finishing,
                if (finishing == 1) @as([]const u8, "") else "s",
            });
            return;
        }
        if (unpinnable > 0) {
            self.ui.flashFmt("{d} probe{s} run their own startup config — press m to pin a kernel, or set it to auto", .{
                unpinnable,
                if (unpinnable == 1) @as([]const u8, "") else "s",
            });
            return;
        }
        if (stale_probe > 0) {
            self.ui.flashFmt("{d} probe{s} cannot pin a kernel — relaunch them, or set q4_0 kernel to auto", .{
                stale_probe,
                if (stale_probe == 1) @as([]const u8, "") else "s",
            });
            return;
        }
        if (awaiting_model > 0) {
            self.ui.flashFmt("press m to choose a model ({d} device{s} waiting)", .{
                awaiting_model,
                if (awaiting_model == 1) @as([]const u8, "") else @as([]const u8, "s"),
            });
            return;
        }
        // Host-local fallback: only when no remote probe could spawn.
        // Kept for the dev loop where bench, synthetic probe, and
        // engine all live on the same machine.
        if (self.engine_bin.len == 0) {
            self.ui.flash(engine_mod.setup_hint);
            return;
        }
        self.ui.flash("no model selected — press m");
    }

    /// The credit plate for this frame, or null when no `--logo` was
    /// named. Built per frame rather than at init because the model
    /// name arrives with the probe's Hello, after the session exists.
    fn credit(self: *Session) ?credit_mod.Credit {
        const named = self.logo orelse return null;
        return .{
            // The plate variant: small enough to sit beside the hero
            // without competing with the number for attention. Non-null
            // because `cli.parse` rejects marks that have none.
            .mark = named.plate.?,
            .mark_sm = named.plate_sm,
            .model = if (self.engine.model.len > 0) self.engine.model else "no model",
            .detail = if (self.credit_line.len > 0) self.credit_line else named.label,
        };
    }

    /// Per-device policies for the frame, with `null` where the policy
    /// does not reach the device — the renderers draw nothing there
    /// rather than a figure that is not in force.
    fn snapshotPolicies(
        self: *const Session,
        buf: *[model_sync.max_targets]?run_policy.Shown,
    ) []const ?run_policy.Shown {
        const count = @min(self.peers.len + 1, self.policies.len);
        for (0..count) |index| {
            buf[index] = if (self.policyManaged(index)) .{
                .policy = self.policies[index],
                // A `--prompt` makes the engine prefill the prompt's
                // own encoded length, so our prefill count is not what
                // ran and does not get printed.
                .prompt_overrides_prefill = self.prompt.len > 0,
            } else null;
        }
        return buf[0..count];
    }

    fn render(self: *Session, view: tui.Viewport) !void {
        var policy_buf: [model_sync.max_targets]?run_policy.Shown = undefined;
        try dashboard.render(.{
            .frame = &self.current,
            .tok_lane = if (self.multi == .race) &self.race_tok_series else &self.tok_lane,
            .prime_lane = &self.prime_lane,
            .engine = self.engine,
            .compare = self.compare,
            .hello = self.helloPtr(),
            .hardware_info = if (self.have_hardware_info) &self.hardware_info else null,
            .peers = self.peers,
            .credit = self.credit(),
            .credit_at = self.logo_at,
            .multi = self.multi,
            .needs_model = !self.hasRunModel(),
            .local_run_live = self.runner.isRunning(),
            .policies = self.snapshotPolicies(&policy_buf),
            .output = .{
                .text = self.output.slice(),
                .truncated = self.output.truncated,
                .complete = self.output.complete,
                .gap = self.output.gap,
                .running = self.engine.progress.isRunning(),
            },
        }, &self.ui, view);
    }
};

/// The dashboard's hold on the terminal, released while a login lets ssh
/// ask on it (`ssh_login.Terminal`) and taken back after.
const DashboardTerminal = struct {
    raw: *tui.RawTty,

    fn owner(self: *DashboardTerminal) ssh_login.Terminal {
        return .{ .context = self, .leave = leave, .enter = enter };
    }

    fn leave(context: *anyopaque) void {
        const self: *DashboardTerminal = @ptrCast(@alignCast(context));
        tty.write(tui.terminal.leave_alt_screen) catch {};
        self.raw.disable();
    }

    fn enter(context: *anyopaque) void {
        const self: *DashboardTerminal = @ptrCast(@alignCast(context));
        self.raw.* = tui.RawTty.enable();
        tty.write(tui.terminal.enter_alt_screen) catch {};
        if (self.raw.enabled) tui.terminal.drainStdin();
        tty.write(tui.terminal.home_and_clear_below) catch {};
    }
};

fn run(session: *Session) !void {
    // Connect peers at startup. Failures aren't fatal — a peer just
    // starts disconnected and the reconnect loop retries it, so
    // `--probe pixel:… --probe pi:…` launches with the Pi unplugged.
    for (session.peers) |*p| p.tryReconnect();

    // Raw mode degrades cleanly when stdin isn't a tty (e.g. piped):
    // the bench runs without keybinds rather than failing.
    var raw_tty = tui.RawTty.enable();
    defer raw_tty.disable();

    var view = tui.Viewport.fromWinsize(tui.terminal.size() orelse default_winsize, theme.limits);
    if (raw_tty.enabled) tui.terminal.watchResize();

    try tty.write(tui.terminal.enter_alt_screen);
    defer tty.write(tui.terminal.leave_alt_screen) catch {};
    if (raw_tty.enabled) tui.terminal.drainStdin();
    // A login from here (adding a host in Compare, `l`) steps out of the
    // dashboard while ssh asks, and back in after.
    var terminal: DashboardTerminal = .{ .raw = &raw_tty };
    ssh_login.setTerminalOwner(terminal.owner());
    defer ssh_login.setTerminalOwner(null);

    // `--model` runs here rather than before `run`, so its sync screen
    // paints inside the alternate screen. Ahead of it, the frames
    // would home the cursor and erase the operator's actual terminal.
    // Peers get a moment to hand over their Hello first: the sink plan
    // asks each device whether it can take a model, and a peer still
    // mid-handshake would be refused.
    if (session.pending_model.len > 0) {
        session.settlePeers();
        try session.selectModelNamed(session.pending_model);
    }

    // First paint before any telemetry lands: the sentinel frame fills
    // the data slots, so the layout appears as one piece the moment the
    // alt screen opens instead of popping in with the first frame.
    try session.render(view);

    // Built per iteration: [sock?, peer socks…, stdin?, engine stdout?,
    // engine stderr?]. Slot meanings shift with which fds are active,
    // so indices are tracked by name rather than by constant.
    var pfds: [cli.max_peers + 4]std.posix.pollfd = undefined;
    var peer_pfd_idx: [cli.max_peers]?usize = @splat(null);
    var prev_flash_active = false;

    main_loop: while (true) {
        var dirty = false;

        if (tui.terminal.takeResize()) {
            if (tui.terminal.size()) |ws| {
                const next = tui.Viewport.fromWinsize(ws, theme.limits);
                if (next.cols != view.cols or next.rows != view.rows) {
                    view = next;
                    // Clear the previous, larger frame's ghost cells in
                    // case the terminal just shrank.
                    try tty.write(tui.terminal.home_and_clear_below);
                    dirty = true;
                }
            }
        }

        if (session.tryReconnect()) dirty = true;
        if (session.remindLogin()) dirty = true;

        // Peer reconnects run on their own clocks, so a slow-returning
        // Pi doesn't gate retries on the Mac. No flash on success —
        // the row going from "disconnected" to live tells the story.
        for (session.peers) |*p| {
            if (p.sock_opt == null) {
                const before = p.have_hello;
                p.tryReconnect();
                if (p.sock_opt != null and !before) dirty = true;
            }
        }

        var npfd: usize = 0;
        // The socket slot is conditional: while disconnected we still
        // want stdin (so `q` quits) and the engine fd (a local run
        // keeps publishing tok/s with no probe attached).
        var sock_idx: ?usize = null;
        if (session.sock_opt) |fd| {
            sock_idx = npfd;
            pfds[npfd] = pollIn(fd);
            npfd += 1;
        }
        for (session.peers, 0..) |*p, pi| {
            if (p.sock_opt) |fd| {
                peer_pfd_idx[pi] = npfd;
                pfds[npfd] = pollIn(fd);
                npfd += 1;
            } else {
                peer_pfd_idx[pi] = null;
            }
        }
        var stdin_idx: ?usize = null;
        if (raw_tty.enabled) {
            stdin_idx = npfd;
            pfds[npfd] = pollIn(std.posix.STDIN_FILENO);
            npfd += 1;
        }
        var engine_idx: ?usize = null;
        if (session.runner.stdout_fd) |fd| {
            engine_idx = npfd;
            pfds[npfd] = pollIn(fd);
            npfd += 1;
        }
        if (session.runner.stderr_fd) |fd| {
            pfds[npfd] = pollIn(fd);
            npfd += 1;
        }

        // EINTR (e.g. SIGWINCH landing during the syscall) is not
        // surfaced here — std.posix.poll auto-restarts on it, so its
        // error set is {NetworkSubsystemFailed, SystemResources,
        // Unexpected}. All three mean the kernel-side poll loop is
        // wedged; restarting the bench is the right move.
        _ = std.posix.poll(pfds[0..npfd], poll_timeout_ms) catch |e| {
            std.debug.print("\nzzzbench: poll failed: {s}\n", .{@errorName(e)});
            return error.PollFailed;
        };

        if (sock_idx) |idx| {
            if (pumpPrimary(session, pfds[idx].revents)) dirty = true;
        }
        for (session.peers, 0..) |*p, pi| {
            const idx = peer_pfd_idx[pi] orelse continue;
            const was_running = p.engine_progress.isRunning();
            if (pumpPeer(p, pfds[idx].revents)) dirty = true;
            if (session.multi == .race and was_running and !p.engine_progress.isRunning()) session.noteComparisonProgress();
        }
        // A peer's Hello lands asynchronously, and it is what carries
        // that device's core count, so the sweep goes here rather than
        // inside `pumpPeer` — which has no session to write into.
        // Unconditional, not gated on `dirty`: a peer that connected
        // during startup has its Hello in hand before anything sets
        // that flag, and gating meant `r` or `p` pressed first would
        // use the seed thread count instead of the device's own.
        session.adoptPeerCoreCounts();

        // An SSH session quiet past `silence_ns` is lost, whatever ssh
        // thinks: drop it and reconnect, which also ends ssh. Checked after
        // the pumps, so data waiting after a long stall — the model picker
        // holds this loop — counts before silence does.
        const now_ns = time_compat.nanoTimestamp();
        if (session.sock_opt != null and wire.silentTooLong(session.endpoint, session.last_heard_ns, now_ns)) {
            session.scheduleReconnect();
            dirty = true;
        }
        for (session.peers) |*p| {
            if (p.sock_opt != null and wire.silentTooLong(p.endpoint, p.last_heard_ns, now_ns)) {
                const was_running = p.engine_progress.isRunning();
                p.scheduleReconnect();
                if (session.multi == .race and was_running and !p.engine_progress.isRunning()) session.noteComparisonProgress();
                dirty = true;
            }
        }

        // Drain stderr first, so error context the child wrote before
        // exiting is captured before we tear it down.
        // Keep pumping on poll timeouts after stdout EOF to collect exit.
        if (pumpEngine(session, if (engine_idx) |idx| pfds[idx].revents else 0)) dirty = true;
        // After the engine pump, not before: a successful run makes the
        // banner and the final report readable in the same iteration,
        // and `noteRunFinished` flashes `engine done`. Warning first
        // meant the build-mode warning was overwritten before it could
        // be read — on the exact path where it matters most.
        if (session.warnDebugEngine()) dirty = true;

        if (stdin_idx) |idx| {
            if (pfds[idx].revents & std.posix.POLL.IN != 0) {
                switch (readKeys(session)) {
                    .quit => break :main_loop,
                    .redraw => dirty = true,
                    .idle => {},
                }
            }
        }

        // Redraw on event edges only: a frame arrived, a key was
        // pressed, or the flash banner expired (so it actually
        // disappears when its timer runs out, not on the probe's next
        // frame). Skipping silent ticks keeps CPU near zero while the
        // probe is paused.
        const flash_active = session.ui.currentFlash() != null;
        if (prev_flash_active and !flash_active) dirty = true;
        prev_flash_active = flash_active;

        if (dirty) try session.render(view);
    }
}

fn pollIn(fd: std.posix.fd_t) std.posix.pollfd {
    return .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
}

fn isLocalEndpoint(endpoint: []const u8) bool {
    if (!std.mem.startsWith(u8, endpoint, "tcp:")) return true;
    const parsed = wire.parseTcpEndpoint(endpoint) catch return false;
    return device_comparison.isLoopback(parsed.host);
}

/// A host target sitting behind the primary. There is only ever one
/// local runner, and its output lands in the primary's state, so a
/// host peer is a target the dashboard has to decline rather than
/// quietly mix in.
fn hasHostPeer(targets: []const model_sync.Target) bool {
    if (targets.len < 2) return false;
    for (targets[1..]) |target| {
        if (target.kind == .host) return true;
    }
    return false;
}

/// Service the primary probe socket. Returns true when a redraw is
/// warranted.
fn pumpPrimary(session: *Session, revents: i16) bool {
    if (revents & wire.sock_err_mask != 0) {
        session.scheduleReconnect();
        return true;
    }
    if (revents & std.posix.POLL.IN == 0) return false;

    const fd = session.sock_opt.?;
    const n = std.posix.read(fd, session.read_buf[session.read_pos..]) catch |e| switch (e) {
        // Sockets stay non-blocking after connect; if poll signalled
        // IN but the data drained between poll and read (rare, but
        // possible across signals), skip this iteration rather than
        // treating it as a disconnect.
        error.WouldBlock => return false,
        else => {
            session.scheduleReconnect();
            return true;
        },
    };
    if (n == 0) {
        session.scheduleReconnect();
        return true;
    }
    session.read_pos += n;
    session.last_heard_ns = time_compat.nanoTimestamp();

    // Drain every full frame the buffer now holds. The probe
    // interleaves TelemetryFrame (128 B) and EngineReport (64 B) on
    // one stream; the magic at buf[0..4] says which is next.
    var dirty = false;
    while (true) {
        const frame = wire.extractFrame(&session.read_buf, &session.read_pos);
        switch (frame) {
            .none => return dirty,
            // Wire desync — the probe's protocol is broken, or we're
            // talking to something else entirely. Reconnecting re-reads
            // Hello and resyncs (or fails with a clear error).
            .desync => {
                session.scheduleReconnect();
                return true;
            },
            else => {
                session.applyFrame(frame);
                dirty = true;
            },
        }
    }
}

fn pumpPeer(p: *Peer, revents: i16) bool {
    if (revents & wire.sock_err_mask != 0) {
        p.scheduleReconnect();
        return true;
    }
    if (revents & std.posix.POLL.IN == 0) return false;

    const n = std.posix.read(p.sock_opt.?, p.read_buf[p.read_pos..]) catch |e| switch (e) {
        error.WouldBlock => return false,
        else => {
            p.scheduleReconnect();
            return true;
        },
    };
    if (n == 0) {
        p.scheduleReconnect();
        return true;
    }
    p.read_pos += n;
    p.last_heard_ns = time_compat.nanoTimestamp();

    var dirty = false;
    while (true) {
        const frame = wire.extractFrame(&p.read_buf, &p.read_pos);
        switch (frame) {
            .none => return dirty,
            .desync => {
                p.scheduleReconnect();
                return true;
            },
            else => dirty = p.applyFrame(frame) or dirty,
        }
    }
}

/// A terminal report, stdout EOF and a successful exit are independent
/// events. Keep the result out of progress, flashes and race history until
/// all three agree. Read at most one burst per poll turn.
fn pumpEngine(session: *Session, revents: i16) bool {
    if (!session.runner.isRunning()) return false;
    return pumpEngineAt(session, revents, time_compat.nanoTimestamp());
}

fn pumpEngineAt(session: *Session, revents: i16, now: i128) bool {
    const runner = &session.runner;
    if (now >= runner.deadline_ns) return failEngine(session, "timed out");
    const was_finishing = runner.term != null or runner.terminal != null;
    runner.drainStderr();
    const term = runner.pollExit();

    var dirty = false;
    const poll = std.posix.POLL;
    if (runner.stdout_fd) |fd| {
        if (revents & (poll.ERR | poll.NVAL) != 0) return failEngine(session, "stdout error");
        // HUP may still have buffered data, including a partial last frame.
        if (revents & (poll.IN | poll.HUP) != 0) {
            const n = std.posix.read(fd, session.report_buf[session.report_pos..]) catch
                return failEngine(session, "stdout read failed");
            if (n == 0) {
                runner.closeStdout();
                if (session.report_pos != 0) return failEngine(session, "truncated stdout frame");
                if (runner.terminal == null) return failEngine(session, "missing final report");
            } else {
                session.report_pos += n;
                dirty = drainReports(session) catch return failEngine(session, "invalid stdout report");
                if (term == null and runner.terminal == null) runner.deadline_ns = now + engine_mod.Runner.idle_ns;
            }
        }
    }
    // The first completion event replaces the idle deadline. Neither
    // buffered output nor the other event starts a second window.
    if (!was_finishing and (term != null or runner.terminal != null)) {
        runner.deadline_ns = now + engine_mod.Runner.finish_ns;
    }
    if (term) |result| {
        switch (result) {
            .exited => |code| if (code != 0) return failEngine(session, "nonzero exit"),
            .signal => return failEngine(session, "terminated by signal"),
            else => return failEngine(session, "could not verify exit"),
        }
        if (runner.stdout_fd == null) {
            const report = runner.terminal.?;
            runner.stop();
            session.applyEngineReport(report);
            return true;
        }
    }
    return dirty;
}

fn failEngine(session: *Session, message: []const u8) bool {
    session.runner.stop();
    session.report_pos = 0;
    session.noteLocalRunStopped();
    const reason = session.runner.firstStderrLine();
    session.ui.flashFmt("engine: {s}", .{if (reason.len > 0) reason else message});
    return true;
}

/// Process every complete frame the last read buffered. Handling one
/// per poll cycle falls behind a fast engine when renders gate the
/// loop.
///
/// This reads the engine's stdout with the same dispatcher the socket
/// path uses. It used to stride the buffer in fixed `EngineReport`
/// lengths, which was true of everything the engine emitted until the
/// engine started emitting text — and a fixed stride over a stream
/// with a variable-length frame in it doesn't misread one frame, it
/// loses the phase of every frame after.
fn drainReports(session: *Session) error{InvalidReport}!bool {
    var dirty = false;
    while (true) {
        const frame = wire.extractFrame(&session.report_buf, &session.report_pos);
        switch (frame) {
            .none => return dirty,
            .desync => return error.InvalidReport,
            .engine_report => |rep| {
                if (rep.version != 1 or rep.phase > engine_mod.phase_done or session.runner.terminal != null)
                    return error.InvalidReport;
                if (rep.phase == engine_mod.phase_done) {
                    if (rep.token_index == 0 or rep.token_index > rep.tokens_total or rep.ts_ns == 0 or
                        !engine_mod.validTokS(rep.decode_tok_s)) return error.InvalidReport;
                    session.runner.terminal = rep;
                } else {
                    session.applyEngineReport(rep);
                    dirty = true;
                }
            },
            .token_text => |chunk| dirty = session.output.push(chunk) or dirty,
            // Only the probe can send telemetry, hello and hardware frames.
            else => return error.InvalidReport,
        }
    }
}

const KeyOutcome = enum { idle, redraw, quit };

fn readKeys(session: *Session) KeyOutcome {
    var key_buf: [16]u8 = undefined;
    const n = std.posix.read(std.posix.STDIN_FILENO, &key_buf) catch 0;
    var outcome: KeyOutcome = .idle;
    for (key_buf[0..n]) |b| {
        switch (b) {
            'q', 'Q', 0x03 => return .quit, // quit + ^C
            'c', 'C' => {
                session.openComparison();
                // The device set and descriptors may have changed. Discard
                // any other keys buffered before the picker opened.
                return .redraw;
            },
            'l', 'L' => {
                session.loginAgain();
                // ssh may have had the terminal: discard what was typed there.
                return .redraw;
            },
            's', 'S' => {
                if (session.multi == .race) {
                    session.ui.sort_race = !session.ui.sort_race;
                    session.ui.flash(if (session.ui.sort_race) "devices sorted by average speed" else "device selection order restored");
                    outcome = .redraw;
                }
            },
            'r', 'R' => {
                // The host-local engine is the only one the bench can
                // stop directly — probe-spawned engines run their
                // lifecycle on the device. Pressing `r` while a local
                // one is alive toggles it off; pressing `r` during a
                // probe-spawned run is a no-op on the probe, which
                // doesn't restart until phase=2 lands. Split view
                // keeps the Mac in step with the phones instead, and
                // `startRun` asks twice before abandoning them all.
                if (session.multi != .race and session.runner.isRunning()) {
                    session.runner.stop();
                    session.noteLocalRunStopped();
                    session.ui.flash("engine stopped");
                } else {
                    session.startRun();
                }
                outcome = .redraw;
            },
            'm', 'M' => {
                _ = session.selectModel();
                outcome = .redraw;
            },
            'p', 'P' => {
                session.editParams();
                outcome = .redraw;
            },
            'o', 'O' => {
                session.ui.show_output = !session.ui.show_output;
                // Say why the panel is empty at the moment it is
                // opened, rather than leaving the user to conclude the
                // toggle is broken.
                if (session.ui.show_output and session.prompt.len == 0) {
                    session.ui.flash("output shown — pass --prompt to get any");
                } else {
                    session.ui.flash(if (session.ui.show_output) "output shown" else "output hidden");
                }
                outcome = .redraw;
            },
            'e', 'E' => {
                session.ui.pending_export = true;
                outcome = .redraw;
            },
            else => {},
        }
    }
    return outcome;
}

const RunTest = struct {
    const EngineFixture = struct {
        directory: std.testing.TmpDir,
        path: [:0]const u8,
        fn deinit(self: *EngineFixture) void {
            std.testing.allocator.free(self.path);
            self.directory.cleanup();
        }
    };

    fn engineFixture() !EngineFixture {
        return scriptedEngine("exit 0");
    }

    fn scriptedEngine(body: []const u8) !EngineFixture {
        var directory = std.testing.tmpDir(.{});
        errdefer directory.cleanup();
        const file = try directory.dir.createFile(std.testing.io, "engine", .{ .permissions = .fromMode(0o755) });
        defer file.close(std.testing.io);
        const contract = @import("engine_contract");
        const script = try std.mem.replaceOwned(u8, std.testing.allocator, @embedFile("testdata/engine-v1.sh"), "@TARGET@", contract.native_target);
        defer std.testing.allocator.free(script);
        const commands = try std.mem.replaceOwned(u8, std.testing.allocator, script, "exit 0", body);
        defer std.testing.allocator.free(commands);
        try file.writeStreamingAll(std.testing.io, commands);
        const path = try directory.dir.realPathFileAlloc(std.testing.io, "engine", std.testing.allocator);
        return .{ .directory = directory, .path = path };
    }

    // Encode the public report as a shell printf argument so bench-run
    // itself owns the pipes and exit status. No subprocess or model.
    const final_report: proto.EngineReport = .{
        .phase = engine_mod.phase_done,
        .ts_ns = std.time.ns_per_s,
        .token_index = 32,
        .tokens_total = 32,
        .decode_tok_s = 32,
        .prefill_tok_s = 128,
    };

    const done = emit(final_report);

    fn emit(comptime report: proto.EngineReport) []const u8 {
        comptime {
            @setEvalBranchQuota(50000);
            var command: []const u8 = "printf '";
            for (std.mem.asBytes(&report)) |byte| command = command ++ std.fmt.comptimePrint("\\{o:0>3}", .{byte});
            return command ++ "'; ";
        }
    }

    fn startHost(session: *Session, body: []const u8) !EngineFixture {
        var fixture = try scriptedEngine(body);
        errdefer fixture.deinit();
        session.engine_bin = fixture.path;
        session.engine_model = model.path;
        session.startRun();
        try std.testing.expect(session.runner.isRunning());
        return fixture;
    }

    // Observe this exact child without reaping it or reading its output.
    fn observe(runner: *engine_mod.Runner, expected: enum { exited, stopped }, status: c_int) !void {
        const wait = @cImport({
            @cInclude("sys/wait.h");
        });
        const pid = runner.child.?.id.?;
        const deadline = time_compat.nanoTimestamp() + 3 * std.time.ns_per_s;
        while (time_compat.nanoTimestamp() < deadline) {
            var info = std.mem.zeroes(wait.siginfo_t);
            try std.testing.expectEqual(0, wait.waitid(wait.P_PID, @intCast(pid), &info, wait.WEXITED | wait.WSTOPPED | wait.WNOWAIT | wait.WNOHANG));
            if (info.si_pid == pid) {
                try std.testing.expectEqual(if (expected == .exited) @as(c_int, wait.CLD_EXITED) else wait.CLD_STOPPED, info.si_code);
                try std.testing.expectEqual(status, info.si_status);
                return;
            }
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        return error.ChildTimeout;
    }

    fn tick(session: *Session) !void {
        const runner = &session.runner;
        var fds = [_]std.posix.pollfd{ pollIn(runner.stdout_fd orelse -1), pollIn(runner.stderr_fd orelse -1) };
        _ = try std.posix.poll(&fds, 10);
        _ = pumpEngine(session, fds[0].revents);
    }

    fn finish(session: *Session, expected: engine_mod.State) !void {
        const deadline = time_compat.nanoTimestamp() + 5 * std.time.ns_per_s;
        while (session.runner.isRunning()) {
            if (time_compat.nanoTimestamp() >= deadline) return error.ChildTimeout;
            try tick(session);
        }
        try std.testing.expectEqual(expected, session.engine.progress.state());
        try std.testing.expectEqual(@as(f32, if (expected == .complete) 32 else 0), session.engine.tok_s);
        try std.testing.expect(session.runner.stdout_fd == null and session.runner.stderr_fd == null);
    }

    const model: model_catalog.Model = .{
        .path = "/models/selected.gguf",
        .name = "selected",
        .quant = "Q4_0",
        .architecture = "qwen3",
        .parameter_count = 600_000_000,
        .size_bytes = 400_000_000,
        .source = .workspace,
    };
    const targets = [_]model_sync.Target{ .{ .kind = .host, .id = "localhost" }, .{ .kind = .android, .id = "test-phone" } };

    fn choose(session: *Session) bool {
        var painter: Session.SyncPainter = .{};
        session.applyModel(session.planSinks(), model, &painter) catch return false;
        return true;
    }

    fn cancel(session: *Session) bool {
        session.ui.flash("model selection cancelled");
        return false;
    }

    fn connectPhone(peer: *Peer) !std.posix.fd_t {
        var fds: [2]std.posix.fd_t = undefined;
        if (std.c.socketpair(@intCast(std.posix.AF.UNIX), @intCast(std.posix.SOCK.STREAM), 0, &fds) != 0) {
            return error.SocketPairFailed;
        }
        peer.sock_opt = fds[0];
        _ = peer.applyFrame(.{ .hello = .{ .has_engine = 1, .proto_version = proto.kernel_pin_min_version } });
        return fds[1];
    }

    fn expectFrame(fd: std.posix.fd_t, expected: []const u8) !void {
        var received: [proto.max_frame_bytes]u8 = undefined;
        var count: usize = 0;
        while (count < expected.len) {
            var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&pfd, 1000));
            const n = try std.posix.read(fd, received[count..expected.len]);
            try std.testing.expect(n > 0);
            count += n;
        }
        try std.testing.expectEqualSlices(u8, expected, received[0..count]);
    }

    fn expectNoRequest(fd: std.posix.fd_t) !void {
        var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&pfd, 0));
    }
};

test "host dashboard checks the exact exit before accepting buffered stdout" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    // With no discovery targets and no connected probe, use local fallback.
    var session = Session.init(.{}, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    inline for (.{ 7, 0 }) |code| {
        var fixture = try RunTest.startHost(&session, RunTest.done ++ std.fmt.comptimePrint("exit {d}", .{code}));
        defer fixture.deinit();
        try RunTest.observe(&session.runner, .exited, code);
        try RunTest.finish(&session, if (code == 0) .complete else .failed);
    }
}

test "host dashboard grants a late terminal report one full finish window" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{}, &.{}, RunTest.targets[0..1], std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    var fixture = try RunTest.startHost(&session, RunTest.done ++ "kill -STOP $$; exit 0");
    defer fixture.deinit();
    const runner = &session.runner;
    try RunTest.observe(runner, .stopped, @intFromEnum(std.posix.SIG.STOP));

    // The child has written the whole report. Simulate 299.9 s of silence
    // before reading it, then let the original idle deadline pass.
    const first = runner.deadline_ns - 100 * std.time.ns_per_ms;
    const end = first + engine_mod.Runner.finish_ns;
    _ = pumpEngineAt(&session, std.posix.POLL.IN, first);
    try std.testing.expect(runner.terminal != null and runner.term == null);
    try std.testing.expectEqual(end, runner.deadline_ns);
    _ = pumpEngineAt(&session, 0, first + std.time.ns_per_s);
    try std.testing.expectEqual(end, runner.deadline_ns);
    try std.testing.expect(session.engine.progress.isRunning());

    try std.posix.kill(runner.child.?.id.?, .CONT);
    try RunTest.observe(runner, .exited, 0);
    _ = pumpEngineAt(&session, 0, end - 2);
    try std.testing.expectEqual(end, runner.deadline_ns);
    _ = pumpEngineAt(&session, std.posix.POLL.HUP, end - 1);
    try std.testing.expectEqual(engine_mod.State.complete, session.engine.progress.state());
    try std.testing.expectEqual(32, session.engine.tok_s);
}

test "host dashboard grants exit one full finish window despite buffered stdout" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{}, &.{}, RunTest.targets[0..1], std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    var fixture = try RunTest.startHost(&session, RunTest.done ++ "exit 0");
    defer fixture.deinit();
    const runner = &session.runner;
    try RunTest.observe(runner, .exited, 0);
    const first = runner.deadline_ns - 100 * std.time.ns_per_ms;
    const end = first + engine_mod.Runner.finish_ns;
    _ = pumpEngineAt(&session, 0, first);
    try std.testing.expect(runner.term != null and runner.terminal == null);
    try std.testing.expectEqual(end, runner.deadline_ns);
    _ = pumpEngineAt(&session, std.posix.POLL.IN, first + std.time.ns_per_s);
    try std.testing.expect(runner.terminal != null);
    try std.testing.expectEqual(end, runner.deadline_ns);
    _ = pumpEngineAt(&session, std.posix.POLL.HUP, end - 1);
    try std.testing.expectEqual(engine_mod.State.complete, session.engine.progress.state());
    try std.testing.expectEqual(32, session.engine.tok_s);
}

test "host dashboard expires idle and finishing runs at their deadlines" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{}, &.{}, RunTest.targets[0..1], std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    for ([_]bool{ false, true }) |finishing| {
        const stop = "kill -STOP $$; exit 0";
        var fixture = try RunTest.startHost(&session, if (finishing) RunTest.done ++ stop else stop);
        defer fixture.deinit();
        const runner = &session.runner;
        try RunTest.observe(runner, .stopped, @intFromEnum(std.posix.SIG.STOP));
        if (finishing) _ = pumpEngineAt(&session, std.posix.POLL.IN, runner.deadline_ns - engine_mod.Runner.idle_ns);
        const end = runner.deadline_ns;
        _ = pumpEngineAt(&session, 0, end - 1);
        try std.testing.expect(session.engine.progress.isRunning());
        _ = pumpEngineAt(&session, 0, end);
        try std.testing.expectEqual(engine_mod.State.failed, session.engine.progress.state());
        try std.testing.expect(!runner.isRunning());
    }
}

test "host dashboard retires both pipes before exit and stays cancellable" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{}, &.{}, RunTest.targets[0..1], std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    const Action = enum { resume_child, cancel, timeout };
    for (std.enums.values(Action)) |action| {
        var fixture = try RunTest.startHost(&session, RunTest.done ++
            "printf '%02048d' 0 >&2; exec 1>&- 2>&-; kill -STOP $$; exit 0");
        defer fixture.deinit();
        const pid = session.runner.child.?.id.?;
        try RunTest.observe(&session.runner, .stopped, @intFromEnum(std.posix.SIG.STOP));
        for (0..8) |_| {
            if (session.runner.stdout_fd == null and session.runner.stderr_fd == null) break;
            try RunTest.tick(&session);
        }
        try std.testing.expect(session.runner.stdout_fd == null and session.runner.stderr_fd == null);
        try std.testing.expectEqual(1024, session.runner.stderr_len);
        try std.testing.expectEqual(engine_mod.State.running, session.engine.progress.state());
        try std.testing.expectEqual(0, session.engine.tok_s);
        try std.testing.expect(!session.engine.progress.have_report);
        switch (action) {
            .resume_child => try std.posix.kill(pid, .CONT),
            .cancel => session.abandonRun(),
            .timeout => session.runner.deadline_ns = 0,
        }
        try RunTest.finish(&session, if (action == .resume_child) .complete else .failed);
        var status: c_int = undefined;
        try std.testing.expectEqual(std.posix.E.CHILD, std.posix.errno(std.c.waitpid(pid, &status, std.posix.W.NOHANG)));
    }
}

test "host dashboard drains a noisy engine while servicing a peer" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    const phone = try RunTest.connectPhone(&peers[0]);
    defer net.close(phone);
    var session = Session.init(.{}, &peers, &RunTest.targets, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    // Two MiB exceeds pipe capacity. Only a reader that keeps draining
    // past the prefix lets the child reach the terminal report.
    var fixture = try RunTest.startHost(&session,
        \\printf 'first line\n' >&2
        \\i=0
        \\while [ "$i" -lt 256 ]; do printf '%08192d' 0 >&2 || exit 9; i=$((i+1)); done
        \\
    ++ RunTest.done ++ "exit 0");
    defer fixture.deinit();
    var stderr = [_]std.posix.pollfd{pollIn(session.runner.stderr_fd.?)};
    try std.testing.expectEqual(1, try std.posix.poll(&stderr, 3000));
    try RunTest.tick(&session);
    try std.testing.expect(session.runner.stderr_len > 0);
    try std.testing.expect(session.runner.pollExit() == null);
    const bytes = std.mem.asBytes(&RunTest.final_report);
    try std.testing.expectEqual(bytes.len, try net.write(phone, bytes));
    var peer = [_]std.posix.pollfd{pollIn(peers[0].sock_opt.?)};
    try std.testing.expectEqual(1, try std.posix.poll(&peer, 1000));
    try std.testing.expect(pumpPeer(&peers[0], peer[0].revents));
    try std.testing.expectEqual(engine_mod.State.complete, peers[0].engine_progress.state());
    try std.testing.expect(session.engine.progress.isRunning());
    try RunTest.finish(&session, .complete);
    try std.testing.expectEqualStrings("first line\n" ++ "0" ** 1013, session.runner.stderrText());
}

test "host dashboard rejects signals, missing or invalid measurements and broken tails" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{}, &.{}, RunTest.targets[0..1], std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    const done = RunTest.done;
    const empty = comptime blk: {
        var report = RunTest.final_report;
        report.token_index = 0;
        break :blk RunTest.emit(report);
    };
    const infinite = comptime blk: {
        var report = RunTest.final_report;
        report.decode_tok_s = std.math.inf(f32);
        break :blk RunTest.emit(report);
    };
    for ([_][]const u8{
        done ++ "kill -KILL $$",
        "exit 0",
        empty ++ "exit 0",
        infinite ++ "exit 0",
        done ++ "printf 'Rzzz123456789'; exit 0",
        done ++ "printf 'junk'; exit 0",
        done ++ done ++ "exit 0",
    }) |body| {
        var fixture = try RunTest.startHost(&session, body);
        defer fixture.deinit();
        try RunTest.finish(&session, .failed);
    }
}

test "run selection starts the local process immediately after the model is applied" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var engine_fixture = try RunTest.engineFixture();
    defer engine_fixture.deinit();
    var session = Session.init(.{ .engine_bin = engine_fixture.path, .workload = .{ .n_generate = 64 } }, &.{}, RunTest.targets[0..1], std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    try std.testing.expect(!session.hasRunModel());
    session.startRunWithPicker(RunTest.choose);
    try std.testing.expectEqualStrings(RunTest.model.path, session.engine_model);
    try std.testing.expect(session.runner.isRunning());
    try std.testing.expect(session.engine.progress.isRunning());
    try std.testing.expectEqual(@as(u32, 64), session.engine.progress.tokens_total);
    try std.testing.expectEqualStrings("engine running (1 device)", session.ui.currentFlash().?);
}

test "run selection cancellation neither launches nor clears the previous result" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var engine_fixture = try RunTest.engineFixture();
    defer engine_fixture.deinit();
    var session = Session.init(.{ .engine_bin = engine_fixture.path }, &.{}, RunTest.targets[0..1], std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    session.engine.tok_s = 42;
    session.tok_lane.push(42);
    session.startRunWithPicker(RunTest.cancel);
    try std.testing.expect(!session.runner.isRunning());
    try std.testing.expect(!session.isAnyRunning());
    try std.testing.expect(session.selection.current() == null);
    try std.testing.expectEqual(@as(f32, 42), session.engine.tok_s);
    try std.testing.expectEqual(@as(usize, 1), session.tok_lane.count);
    try std.testing.expectEqualStrings("model selection cancelled", session.ui.currentFlash().?);
}

test "run selection launches the Mac and sends one phone request with its model and policy" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    const phone = try RunTest.connectPhone(&peers[0]);
    defer net.close(phone);
    var engine_fixture = try RunTest.engineFixture();
    defer engine_fixture.deinit();
    var session = Session.init(.{ .multi = .race, .engine_bin = engine_fixture.path, .engine_model = RunTest.model.path, .workload = .{ .prompt = "shared prompt" } }, &peers, &RunTest.targets, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    session.model_paths[1] = "/data/local/tmp/selected.gguf";
    session.policies[1] = .{ .threads = 2, .n_prompt = 16, .n_generate = 64 };
    session.startRun();
    try std.testing.expect(session.runner.isRunning());
    try std.testing.expect(session.engine.progress.isRunning());
    try std.testing.expect(peers[0].engine_progress.isRunning());
    try std.testing.expectEqual(@as(u32, 64), peers[0].engine_progress.tokens_total);
    try std.testing.expectEqualStrings("engine running (2 devices)", session.ui.currentFlash().?);
    var frame_buf: [proto.max_frame_bytes]u8 align(8) = undefined;
    const expected = try proto.RunSpec.encode(&frame_buf, .{
        .model = session.model_paths[1],
        .prompt = "shared prompt",
        .threads = 2,
        .n_prompt = 16,
        .n_generate = 64,
        .run_now = true,
        .want_text = true,
    });
    try RunTest.expectFrame(phone, expected);
    session.startRun();
    try RunTest.expectNoRequest(phone);
}

test "run selection sync failure launches neither device and preserves the previous result" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    const phone = try RunTest.connectPhone(&peers[0]);
    defer net.close(phone);
    var engine_fixture = try RunTest.engineFixture();
    defer engine_fixture.deinit();
    var session = Session.init(.{ .multi = .race, .engine_bin = engine_fixture.path, .engine_model = "/models/old.gguf" }, &peers, &RunTest.targets, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    var requested = RunTest.model;
    requested.path = "/nonexistent-zzzbench-test/requested.gguf";
    _ = try session.selection.request(std.testing.allocator, requested);
    session.model_sync_required = true;
    session.engine.tok_s = 42;
    session.tok_lane.push(42);
    session.startRun();
    try std.testing.expect(!session.runner.isRunning());
    try std.testing.expect(!session.isAnyRunning());
    try std.testing.expect(session.model_sync_required);
    try std.testing.expectEqualStrings(requested.path, session.selection.current().?.path);
    try std.testing.expectEqual(@as(f32, 42), session.engine.tok_s);
    try std.testing.expectEqual(@as(usize, 1), session.tok_lane.count);
    try std.testing.expectEqualStrings("model sync failed: FileNotFound", session.ui.currentFlash().?);
    try RunTest.expectNoRequest(phone);
}

test "changing comparison devices clears stale results and preserves selected model and policies" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var old_peers = [_]Peer{.{ .label = "old", .endpoint = "tcp:8001" }};
    var session = Session.init(.{ .endpoint = "tcp:8000", .engine_model = "/models/shared.gguf" }, &old_peers, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    session.engine.tok_s = 99;
    session.tok_lane.push(99);
    session.model_paths[0] = "/old-device/model.gguf";
    _ = try session.selection.request(std.testing.allocator, .{
        .path = "/models/shared.gguf",
        .name = "shared",
        .quant = "Q4_0",
        .architecture = "qwen3",
        .parameter_count = 600_000_000,
        .size_bytes = 400_000_000,
        .source = .workspace,
    });
    var new_peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8003" }};
    const targets = [_]model_sync.Target{ .{ .kind = .host, .id = "localhost" }, .{ .kind = .android, .id = "phone" } };
    var policies: [model_sync.max_targets]RunPolicy = @splat(.{});
    policies[0] = .{ .threads = 8, .n_prompt = 128, .n_generate = 64 };
    policies[1] = .{ .threads = 2, .n_prompt = 128, .n_generate = 64 };
    session.replaceDevices("tcp:8002", &new_peers, &targets, @splat(""), policies, @splat(true));
    defer session.deinit();
    try std.testing.expectEqualStrings("tcp:8002", session.endpoint);
    try std.testing.expectEqualStrings("phone", session.peers[0].label);
    try std.testing.expectEqual(cli.Multi.race, session.multi);
    try std.testing.expectEqual(@as(usize, 0), session.tok_lane.count);
    try std.testing.expectEqual(engine_mod.State.never_ran, session.engine.progress.state());
    try std.testing.expectEqualStrings("", session.model_paths[0]);
    try std.testing.expectEqualStrings("/models/shared.gguf", session.selection.current().?.path);
    try std.testing.expectEqual(@as(u32, 2), session.policies[1].threads);
    try std.testing.expect(session.threads_pinned[1]);
    try std.testing.expect(!session.hasRunModel());
}

test "comparison startup blocks reruns and changes while a peer is loading" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    var session = Session.init(.{ .endpoint = "tcp:8000", .multi = .race }, &peers, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    session.markRunStarted(1, 64);
    try std.testing.expect(session.isAnyRunning());
    session.startRun();
    try std.testing.expectEqualStrings(Session.abandon_prompt, session.ui.currentFlash().?);
    session.editParams();
    try std.testing.expectEqualStrings("finish the current benchmark before changing params", session.ui.currentFlash().?);
    try std.testing.expect(!session.selectModel());
    session.openComparison();
    try std.testing.expectEqualStrings("finish the current benchmark before changing devices", session.ui.currentFlash().?);
    try std.testing.expectEqual(@as(u32, 64), peers[0].engine_progress.tokens_total);
    try std.testing.expect(peers[0].engine_progress.isRunning());
}

test "an unsupported model is refused before changing or syncing the active model" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{ .endpoint = "tcp:8000", .engine_model = "/models/working.gguf" }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    const model: model_catalog.Model = .{
        .path = "/models/bge.gguf",
        .name = "BGE",
        .quant = "F16",
        .architecture = "bert",
        .parameter_count = 33_000_000,
        .size_bytes = 67_000_000,
        .source = .huggingface,
    };
    var painter: Session.SyncPainter = .{};
    try std.testing.expectError(error.UnsupportedDecodeModel, session.applyModel(.{}, model, &painter));
    try std.testing.expectEqualStrings("/models/working.gguf", session.engine_model);
    try std.testing.expect(!session.model_sync_required);
    try std.testing.expect(session.selection.current() == null);
    try std.testing.expect(std.mem.indexOf(u8, session.ui.currentFlash().?, "Embedding model") != null);
}

test "Mac-only run with missing setup keeps its result and gives one recovery action" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    const targets = [_]model_sync.Target{.{ .kind = .host, .id = "localhost" }};
    var session = Session.init(.{}, &.{}, &targets, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    session.engine.tok_s = 42;
    session.startRun();
    try std.testing.expectEqualStrings(engine_mod.setup_hint, session.ui.currentFlash().?);
    try std.testing.expectEqual(@as(f32, 42), session.engine.tok_s);
    try std.testing.expect(!session.runner.isRunning());
}

test "comparison keeps the completed host chart and waits for the last device" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    var session = Session.init(.{ .endpoint = "tcp:8000", .multi = .race }, &peers, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    session.markRunStarted(1, 64);
    var report = std.mem.zeroes(proto.EngineReport);
    report.phase = engine_mod.phase_done;
    report.token_index = 64;
    report.tokens_total = 64;
    report.decode_tok_s = 300;
    session.applyEngineReport(report);
    try std.testing.expectEqualStrings("1/2 finished · waiting for remaining devices", session.ui.currentFlash().?);
    for (0..300) |_| session.applyFrame(.{ .telemetry = proto.sentinelFrame(1) });
    try std.testing.expectEqual(@as(usize, 1), session.race_tok_series.count);
    try std.testing.expectEqual(@as(f32, 300), session.race_tok_series.avg());
    report.decode_tok_s = 2.5;
    _ = peers[0].applyFrame(.{ .engine_report = report });
    session.noteComparisonProgress();
    try std.testing.expectEqualStrings("comparison complete · 2 devices", session.ui.currentFlash().?);
    session.resetRun();
    try std.testing.expectEqual(@as(usize, 0), session.race_tok_series.count);
}

test "a probe's report without a usable rate is no figure, no history and no result" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    for ([_]f32{ std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32), -5, 0 }) |bad| {
        var session = Session.init(.{ .endpoint = "tcp:8000" }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
        var report: proto.EngineReport = .{ .phase = engine_mod.phase_decode, .ts_ns = 1, .token_index = 8, .tokens_total = 64, .decode_tok_s = 30, .prefill_tok_s = 0 };
        session.applyFrame(.{ .engine_report = report });
        report.decode_tok_s = bad;
        session.applyFrame(.{ .engine_report = report });
        try std.testing.expectEqual(@as(f32, 30), session.engine.tok_s);

        report.phase = engine_mod.phase_done;
        report.token_index = 64;
        session.applyFrame(.{ .engine_report = report });
        try std.testing.expectEqual(@as(f32, 0), session.engine.tok_s);
        try std.testing.expectEqual(engine_mod.State.failed, session.engine.progress.state());
        try std.testing.expectEqualStrings("engine finished without a result", session.ui.currentFlash().?);
    }
}

test "both hero lanes advance on every telemetry frame, whatever load it carries" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{ .endpoint = "tcp:8000" }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    var frame = proto.sentinelFrame(1);
    for ([_]f32{ 40, std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }, 1..) |util, ticks| {
        frame.cpu_util_pct[0] = util;
        session.applyFrame(.{ .telemetry = frame });
        try std.testing.expectEqual(ticks, session.tok_lane.count);
        try std.testing.expectEqual(ticks, session.prime_lane.count);
    }
}

test "a rate typed with --engine is never drawn as what the engine did" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    const typed: engine_mod.Engine = .{ .name = "zzz", .tok_s = 999.25 };
    var session = Session.init(.{ .endpoint = "tcp:8000", .engine = typed }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    // A run this dashboard did not start, met in its prefill.
    var report: proto.EngineReport = .{ .phase = engine_mod.phase_prefill, .ts_ns = 1, .token_index = 0, .tokens_total = 64, .decode_tok_s = 0, .prefill_tok_s = 0 };
    session.applyFrame(.{ .engine_report = report });
    session.applyFrame(.{ .telemetry = proto.sentinelFrame(1) });
    try std.testing.expect(session.engine.progress.isRunning());
    try std.testing.expectEqual(1, session.tok_lane.count);
    try std.testing.expectEqual(0, session.tok_lane.maxRecent(2));

    report.phase = engine_mod.phase_decode;
    report.token_index = 8;
    report.decode_tok_s = 30;
    session.applyFrame(.{ .engine_report = report });
    session.applyFrame(.{ .telemetry = proto.sentinelFrame(2) });
    try std.testing.expectEqual(2, session.tok_lane.count);
    try std.testing.expectEqual(30, session.tok_lane.maxRecent(2));
}

test "a second r abandons a comparison whose device never reports" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    var session = Session.init(.{ .endpoint = "tcp:8000", .multi = .race }, &peers, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    // The probe took the run and went silent: no report will ever clear it.
    session.markRunStarted(1, 64);
    session.startRun();
    try std.testing.expect(session.isAnyRunning());
    // An unrelated flash in between disarms the prompt rather than
    // letting a stray keypress land on a confirmation nobody can see.
    session.ui.flash("output shown");
    session.startRun();
    try std.testing.expect(session.isAnyRunning());
    try std.testing.expectEqualStrings(Session.abandon_prompt, session.ui.currentFlash().?);
    session.startRun();
    try std.testing.expect(!session.isAnyRunning());
    try std.testing.expectEqual(engine_mod.State.failed, peers[0].engine_progress.state());
    try std.testing.expectEqualStrings("comparison abandoned · 1 device marked failed", session.ui.currentFlash().?);
    try std.testing.expect(peers[0].engine_progress.abandoned);
}

test "an abandoned device's late reports are not drawn as the next run" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    const phone = try RunTest.connectPhone(&peers[0]);
    defer net.close(phone);
    var engine_fixture = try RunTest.engineFixture();
    defer engine_fixture.deinit();
    var session = Session.init(.{ .multi = .race, .engine_bin = engine_fixture.path, .engine_model = RunTest.model.path }, &peers, &RunTest.targets, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    session.model_paths[1] = "/data/local/tmp/selected.gguf";
    session.policies[1] = .{ .threads = 2, .n_prompt = 16, .n_generate = 64 };
    session.startRun();
    var spec_buf: [proto.max_frame_bytes]u8 align(8) = undefined;
    const first = try proto.RunSpec.encode(&spec_buf, .{ .model = session.model_paths[1], .prompt = "", .threads = 2, .n_prompt = 16, .n_generate = 64, .run_now = true, .want_text = false });
    try RunTest.expectFrame(phone, first);

    // The phone is slow, not dead. The operator gives up on it anyway.
    session.startRun();
    session.startRun();
    try std.testing.expect(!session.isAnyRunning());
    // The Mac's engine is gone for good; only the phone can report late.
    try std.testing.expect(!session.engine.progress.abandoned);
    try std.testing.expect(peers[0].engine_progress.abandoned);

    // New params, then the old run — still at t2 — finally reports.
    session.policies[1].threads = 8;
    var report = std.mem.zeroes(proto.EngineReport);
    report.phase = engine_mod.phase_decode;
    report.token_index = 8;
    report.tokens_total = 64;
    report.decode_tok_s = 2.5;
    _ = peers[0].applyFrame(.{ .engine_report = report });
    try std.testing.expectEqual(engine_mod.State.failed, peers[0].engine_progress.state());
    try std.testing.expectEqual(@as(usize, 0), peers[0].tok_series.count);
    try std.testing.expect(!peers[0].have_engine_report);

    // `r` leaves it out rather than ask a busy probe that would ignore
    // the request and answer with the old run.
    session.startRun();
    try RunTest.expectNoRequest(phone);
    try std.testing.expect(session.runner.isRunning());
    try std.testing.expectEqualStrings("engine running (1 device) · 1 still finishing an abandoned run", session.ui.currentFlash().?);
    _ = peers[0].applyFrame(.{ .engine_report = report });
    try std.testing.expectEqual(@as(usize, 0), peers[0].tok_series.count);

    // The old run's terminal report is the phone saying it is free.
    report.phase = engine_mod.phase_done;
    report.token_index = 64;
    _ = peers[0].applyFrame(.{ .engine_report = report });
    try std.testing.expect(!peers[0].engine_progress.abandoned);
    try std.testing.expectEqual(engine_mod.State.never_ran, peers[0].engine_progress.state());
}

test "a session drawn before its primary connects has an empty Hello, not stale bytes" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{ .endpoint = "tcp:8000" }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    const hello = session.helloPtr();
    try std.testing.expectEqualStrings("", proto.Hello.nameSlice(&hello.device_name));
    try std.testing.expectEqualStrings("", proto.Hello.nameSlice(&hello.model_name));
    try std.testing.expectEqualStrings("", proto.Hello.sourceSlice(&hello.source));
    try std.testing.expectEqual(@as(u8, 0), hello.has_engine);
}

test "a device set that cannot share the selected model is recognised before it is installed" {
    const host: model_sync.Target = .{ .kind = .host, .id = "localhost" };
    const phone: model_sync.Target = .{ .kind = .android, .id = "pixel" };
    const iphone: model_sync.Target = .{ .kind = .unsupported };
    try std.testing.expect(!Session.mixesModelSupport(&.{ host, phone }));
    try std.testing.expect(Session.mixesModelSupport(&.{ host, phone, iphone }));
    // All-manual is not mixed: the host-local runner is the one sink.
    try std.testing.expect(!Session.mixesModelSupport(&.{ iphone, iphone }));
}

test "a kept Android device that dropped off is prepared again, a connected one is not" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    var session = Session.init(.{ .multi = .race }, &peers, &RunTest.targets, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    // Replugged: the forward behind `tcp:8001` is gone.
    try std.testing.expect(session.needsPreparing(1));
    // The Mac has no forward to lose, connected or not.
    try std.testing.expect(!session.needsPreparing(0));
    const phone = try RunTest.connectPhone(&peers[0]);
    defer net.close(phone);
    try std.testing.expect(!session.needsPreparing(1));
}

test "a comparison does not wait on a device that never took the run" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    var session = Session.init(.{ .endpoint = "tcp:8000", .multi = .race }, &peers, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    // `r` reached the Mac only; the phone's probe was not up to take it.
    session.markRunStarted(0, 64);
    var report = std.mem.zeroes(proto.EngineReport);
    report.phase = engine_mod.phase_done;
    report.token_index = 64;
    report.tokens_total = 64;
    report.decode_tok_s = 300;
    session.applyEngineReport(report);
    try std.testing.expectEqual(engine_mod.State.never_ran, peers[0].engine_progress.state());
    try std.testing.expectEqualStrings("comparison complete · 1 of 2 devices ran", session.ui.currentFlash().?);
}

test "a bands session does not feed the split-view series" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{ .endpoint = "tcp:8000" }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    var report = std.mem.zeroes(proto.EngineReport);
    report.phase = engine_mod.phase_decode;
    report.token_index = 8;
    report.tokens_total = 64;
    report.decode_tok_s = 40;
    session.applyEngineReport(report);
    try std.testing.expectEqual(@as(usize, 0), session.race_tok_series.count);
    try std.testing.expectEqual(@as(f32, 40), session.engine.tok_s);
}

test "a device added to a comparison is not seeded with the primary's thread count" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    var session = Session.init(.{ .endpoint = "tcp:8000", .multi = .race, .workload = .{ .n_generate = 128 } }, &peers, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    // The operator moved the Mac's thread count in the params grid.
    session.policies[0].threads = 12;
    session.threads_pinned[0] = true;
    session.policies[1].threads = 6;

    const current = try session.currentDevices(scratch.allocator());
    var both: device_picker.Selection = .{};
    try both.append(0);
    try both.append(1);
    const set = try session.prepareDeviceSet(scratch.allocator(), current, current, both);

    // Devices already in the comparison keep what they had...
    try std.testing.expectEqual(@as(u32, 12), set.policies[0].threads);
    try std.testing.expect(set.pinned[0]);
    try std.testing.expectEqual(@as(u32, 6), set.policies[1].threads);
    try std.testing.expect(!set.pinned[1]);
    // ...and a slot a new device would take starts from the launch
    // defaults, unpinned, so it can adopt its own core count — while
    // still sharing the token counts that make the columns comparable.
    try std.testing.expectEqual((cli.Workload{}).policy().threads, set.policies[2].threads);
    try std.testing.expect(!set.pinned[2]);
    try std.testing.expectEqual(@as(u32, 128), set.policies[2].n_generate);
    // Owned by the set's arena, not borrowed from the devices it replaces.
    try std.testing.expectEqualStrings("tcp:8000", set.endpoint);
    try std.testing.expect(set.endpoint.ptr != session.endpoint.ptr);
    try std.testing.expectEqualStrings("phone", set.peers[0].label);
    try std.testing.expect(set.peers[0].label.ptr != peers[0].label.ptr);
}

test "a typed thread count holds a device to it, and the default gives way" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    const hello: proto.Hello = .{ .perf_cores = 8 };
    for ([_]struct { typed: ?u32, threads: u32 }{ .{ .typed = 6, .threads = 6 }, .{ .typed = null, .threads = 8 } }) |case| {
        var session = Session.init(.{ .workload = .{ .threads = case.typed } }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
        session.adoptCoreCount(0, &hello);
        try std.testing.expectEqual(case.threads, session.policies[0].threads);
    }
}

test "device selection waits for a running peer even when the primary is idle" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    var session = Session.init(.{}, &peers, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    try std.testing.expect(!session.isAnyRunning());
    peers[0].engine_progress = .{ .have_report = true, .phase = engine_mod.phase_decode };
    try std.testing.expect(session.isAnyRunning());
}

test "a disconnected manual device is not mistaken for this Mac during comparison" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{ .endpoint = "tcp:8100", .engine_bin = "/host/engine" }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    const current = try session.currentDevices(scratch.allocator());
    try std.testing.expectEqualStrings("tcp:8100", current[0].id);
    try std.testing.expectEqualStrings("manual", current[0].transport);
}

test "this Mac's probe on a local endpoint is this Mac, whether it samples or not" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    for ([_][]const u8{ proto.source_darwin, "synthetic" }) |source| {
        var session = Session.init(.{ .endpoint = "tcp:7779", .engine_bin = "/host/engine" }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
        defer session.deinit();
        var fds: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(@intCast(std.posix.AF.UNIX), @intCast(std.posix.SOCK.STREAM), 0, &fds));
        defer net.close(fds[1]);
        session.sock_opt = fds[0];
        var hello: proto.Hello = .{ .platform = proto.platform_darwin };
        @memcpy(hello.source[0..source.len], source);
        session.hello_buf = std.mem.toBytes(hello);
        const current = try session.currentDevices(scratch.allocator());
        try std.testing.expectEqualStrings("localhost", current[0].id);
        try std.testing.expectEqualStrings("local", current[0].transport);
    }
}

test "failed comparison model sync keeps the requested model pending" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{ .multi = .race, .engine_bin = "/host/engine", .engine_model = "/models/old.gguf" }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    const model: model_catalog.Model = .{
        .path = "/nonexistent-zzzbench-test/requested.gguf",
        .name = "requested",
        .quant = "Q4_0",
        .architecture = "qwen3",
        .parameter_count = 600_000_000,
        .size_bytes = 400_000_000,
        .source = .workspace,
    };
    var painter: Session.SyncPainter = .{};
    var plan: Session.SinkPlan = .{};
    plan.sinks[0] = .{ .target = .{ .kind = .android, .id = "unreachable-test-device" }, .socket = 0 };
    plan.len = 1;
    try std.testing.expectError(error.ModelSyncFailed, session.applyModel(plan, model, &painter));
    try std.testing.expectEqualStrings(model.path, session.selection.current().?.path);
    try std.testing.expect(!session.hasRunModel());
}

/// Alpha over SSH, this Mac, and beta over SSH, with a script standing in for
/// each ssh command. Both models are the same 24 bytes, so one digest answers
/// for them.
const SelectTest = struct {
    const failing_io = @import("failing_io.zig");

    /// The smallest GGUF: version 3, no tensors, no metadata.
    const gguf = "GGUF" ++ "\x03\x00\x00\x00" ++ "\x00" ** 16;
    const hashed = "echo 'a4e5e156ddec27e286f75328784d7106b60a4eb1d246e950a001a3f944fbda99  -'";
    /// A shell that says nothing: the model directory cannot be prepared.
    const no_answer = "exit 0";

    fn slot(comptime path: []const u8) []const u8 {
        return "printf '" ++ ssh_store.marker ++ "\\n" ++ path ++ "\\n24\\n/dev/sda1 9 1 8 1%% /srv\\n'";
    }

    const targets = [_]model_sync.Target{
        .{ .kind = .ssh, .id = "ssh:alpha" },
        .{ .kind = .host, .id = "localhost" },
        .{ .kind = .ssh, .id = "ssh:beta" },
    };

    directory: std.testing.TmpDir,
    /// The workspace, with `First-1B` and `Other-2B` in its catalogue.
    root: [:0]const u8,
    environ: std.process.Environ.Map,
    peers: [2]Peer = .{ .{ .label = "Mac", .endpoint = "tcp:7779" }, .{ .label = "beta", .endpoint = "ssh:beta:/srv/zzz" } },
    session: Session = undefined,
    /// The far ends of the connections to alpha and beta.
    probes: [2]std.posix.fd_t = undefined,

    /// A session on the first `count` devices. `self` stays where it is until
    /// `deinit`: the session points into it.
    fn init(self: *SelectTest, io: std.Io, gpa: std.mem.Allocator, count: usize) !void {
        var directory = std.testing.tmpDir(.{});
        errdefer directory.cleanup();
        try directory.dir.createDirPath(std.testing.io, "fixtures/models");
        for ([_][]const u8{ "First-1B", "Other-2B" }) |name| {
            var path_buf: [64]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buf, "fixtures/models/{s}-Q4_0.gguf", .{name});
            try directory.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = gguf });
        }
        const root = try directory.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        self.* = .{ .directory = directory, .root = root, .environ = .init(std.testing.allocator) };
        ssh_transport.setClient(.{ .path = "/usr/bin/ssh", .failure = null });
        self.session = Session.init(
            .{ .multi = .race, .endpoint = "ssh:alpha:/srv/zzz", .engine_bin = "/host/engine" },
            self.peers[0 .. count - 1],
            targets[0..count],
            gpa,
            io,
            root,
            root,
            &self.environ,
        );
        try self.connectAlpha();
        self.probes[1] = try RunTest.connectPhone(&self.peers[1]);
    }

    fn connectAlpha(self: *SelectTest) !void {
        var alpha: Peer = .{ .label = "alpha", .endpoint = "ssh:alpha:/srv/zzz" };
        self.probes[0] = try RunTest.connectPhone(&alpha);
        self.session.sock_opt = alpha.sock_opt;
        self.session.hello_buf = std.mem.toBytes(alpha.helloPtr().*);
    }

    fn deinit(self: *SelectTest) void {
        self.session.deinit();
        for (&self.peers) |*peer| peer.deinit();
        for (self.probes) |fd| if (fd >= 0) net.close(fd);
        ssh_transport.setClient(.{});
        self.environ.deinit();
        std.testing.allocator.free(self.root);
        self.directory.cleanup();
    }

    /// Choose a file of the catalogue from memory that is gone after.
    fn choose(self: *SelectTest, comptime name: []const u8) !void {
        var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer scratch.deinit();
        const path = try std.fs.path.join(scratch.allocator(), &.{ self.root, "fixtures/models", name ++ "-Q4_0.gguf" });
        const model = try model_catalog.inspect(scratch.allocator(), scratch.allocator(), path, .workspace);
        var painter: Session.SyncPainter = .{};
        try self.session.applyModel(self.session.planSinks(), model, &painter);
    }

    /// Every string the session runs a model by names `name`.
    fn expectRunning(self: *SelectTest, comptime name: []const u8) !void {
        const file = name ++ "-Q4_0.gguf";
        try std.testing.expectEqualStrings("/alpha/" ++ file, self.session.model_paths[0]);
        try std.testing.expectEqualStrings("", self.session.model_paths[1]);
        try std.testing.expectEqualStrings(if (self.session.peers.len == 2) "/beta/" ++ file else "", self.session.model_paths[2]);
        try std.testing.expectEqualStrings(self.root, self.session.engine_model[0..self.root.len]);
        try std.testing.expectEqualStrings("/fixtures/models/" ++ file, self.session.engine_model[self.root.len..]);
    }

    fn expectChosen(self: *SelectTest, comptime name: []const u8) !void {
        const model = self.session.selection.current().?;
        try std.testing.expectEqualStrings(name, model.name);
        try std.testing.expectEqualStrings(self.root, model.path[0..self.root.len]);
        try std.testing.expectEqualStrings("/fixtures/models/" ++ name ++ "-Q4_0.gguf", model.path[self.root.len..]);
    }

    /// The probe on `fd` is next asked for `path`, to load it or to run it.
    fn expectSpec(self: *SelectTest, fd: std.posix.fd_t, path: []const u8, run_now: bool) !void {
        const policy = self.session.policyFor(0);
        var spec_buf: [proto.max_frame_bytes]u8 align(8) = undefined;
        try RunTest.expectFrame(fd, try proto.RunSpec.encode(&spec_buf, .{
            .model = path,
            .prompt = "",
            .threads = policy.threads,
            .n_prompt = policy.n_prompt,
            .n_generate = policy.n_generate,
            .run_now = run_now,
            .want_text = false,
        }));
    }
};

test "r retries the model its second device did not get, and every device then runs it" {
    const io = SelectTest.failing_io.spawnAfter(&.{
        // The first choice reaches both devices.
        SelectTest.slot("/alpha/First-1B-Q4_0.gguf"), SelectTest.hashed,
        SelectTest.slot("/beta/First-1B-Q4_0.gguf"),  SelectTest.hashed,
        // The next one reaches only alpha.
        SelectTest.slot("/alpha/Other-2B-Q4_0.gguf"), SelectTest.hashed,
        SelectTest.no_answer,
            // The retry: alpha is recorded as having it, beta takes it.
                                SelectTest.slot("/alpha/Other-2B-Q4_0.gguf"),
        SelectTest.slot("/beta/Other-2B-Q4_0.gguf"),  SelectTest.hashed,
    }, error.FileNotFound);
    var fixture: SelectTest = undefined;
    try fixture.init(io, std.testing.allocator, 3);
    defer fixture.deinit();
    const session = &fixture.session;

    try fixture.choose("First-1B");
    try fixture.expectRunning("First-1B");
    try fixture.expectChosen("First-1B");
    try std.testing.expect(session.hasRunModel());
    for (fixture.probes, [_][]const u8{ "/alpha/First-1B-Q4_0.gguf", "/beta/First-1B-Q4_0.gguf" }) |fd, path| {
        try fixture.expectSpec(fd, path, false);
    }

    try std.testing.expectError(error.ModelSyncFailed, fixture.choose("Other-2B"));
    try std.testing.expectEqualStrings("model sync failed: SshQueryMalformed", session.ui.currentFlash().?);
    // Asked for, on one device of two: nothing runs it, and nothing runs the
    // first beside it either.
    try fixture.expectChosen("Other-2B");
    try fixture.expectRunning("First-1B");
    try std.testing.expect(session.model_sync_required);
    try std.testing.expect(!session.hasRunModel());
    for (fixture.probes) |fd| try RunTest.expectNoRequest(fd);

    session.startRun();
    try fixture.expectChosen("Other-2B");
    try fixture.expectRunning("Other-2B");
    try std.testing.expect(!session.model_sync_required);
    try std.testing.expect(session.hasRunModel());
    for (fixture.probes, [_][]const u8{ "/alpha/Other-2B-Q4_0.gguf", "/beta/Other-2B-Q4_0.gguf" }) |fd, path| {
        try fixture.expectSpec(fd, path, false);
        try fixture.expectSpec(fd, path, true);
        try RunTest.expectNoRequest(fd);
    }
}

test "a device that hangs up before it is told of its model is told on the retry" {
    const io = SelectTest.failing_io.spawnAfter(&.{
        SelectTest.slot("/alpha/First-1B-Q4_0.gguf"), SelectTest.hashed,
        SelectTest.slot("/alpha/Other-2B-Q4_0.gguf"), SelectTest.hashed,
        SelectTest.slot("/alpha/Other-2B-Q4_0.gguf"),
    }, error.FileNotFound);
    var fixture: SelectTest = undefined;
    try fixture.init(io, std.testing.allocator, 2);
    defer fixture.deinit();
    const session = &fixture.session;
    try fixture.choose("First-1B");

    net.close(fixture.probes[0]);
    fixture.probes[0] = -1;
    try std.testing.expectError(error.ModelSelectFailed, fixture.choose("Other-2B"));
    // The file is there, so nothing names the first model any more; the probe
    // does not know, so nothing runs yet.
    try fixture.expectRunning("Other-2B");
    try fixture.expectChosen("Other-2B");
    try std.testing.expect(session.model_sync_required);
    try std.testing.expect(!session.hasRunModel());

    net.close(session.sock_opt.?);
    session.sock_opt = null;
    try fixture.connectAlpha();
    session.startRun();
    try fixture.expectRunning("Other-2B");
    try std.testing.expect(!session.model_sync_required);
    try fixture.expectSpec(fixture.probes[0], "/alpha/Other-2B-Q4_0.gguf", false);
    try fixture.expectSpec(fixture.probes[0], "/alpha/Other-2B-Q4_0.gguf", true);
}

/// Change the model of a session whose memory comes from `gpa`. A failure must
/// leave the devices on the model they have.
fn changeModel(gpa: std.mem.Allocator) !void {
    const io = SelectTest.failing_io.spawnAfter(&.{
        SelectTest.slot("/alpha/First-1B-Q4_0.gguf"), SelectTest.hashed,
        SelectTest.slot("/alpha/Other-2B-Q4_0.gguf"), SelectTest.hashed,
    }, error.FileNotFound);
    var fixture: SelectTest = undefined;
    try fixture.init(io, std.testing.allocator, 2);
    defer fixture.deinit();
    try fixture.choose("First-1B");
    fixture.session.allocator = gpa;
    fixture.choose("Other-2B") catch |err| {
        try std.testing.expectEqual(error.ModelSyncFailed, err);
        try fixture.expectRunning("First-1B");
        // A choice there was no memory to keep was never made.
        if (fixture.session.hasRunModel()) try fixture.expectChosen("First-1B") else try fixture.expectChosen("Other-2B");
        if (!std.mem.eql(u8, "model sync failed: OutOfMemory", fixture.session.ui.currentFlash().?)) return err;
        return error.OutOfMemory;
    };
    try fixture.expectRunning("Other-2B");
    try fixture.expectChosen("Other-2B");
}

test "running out of memory while changing the model leaves the old one on every device" {
    const failing_allocator = @import("failing_allocator.zig");
    try failing_allocator.checkEach(changeModel, .{});
}

test "changing the model many times keeps the memory of one selection" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "fixtures/models");
    for ([_][]const u8{ "First-1B", "Other-2B", "Third-3B" }) |name| {
        var path_buf: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "fixtures/models/{s}-Q4_0.gguf", .{name});
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = SelectTest.gguf });
    }
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var session = Session.init(.{ .engine_bin = "/host/engine" }, &.{}, RunTest.targets[0..1], counting.allocator(), std.testing.io, root, "/cache", &environ);
    defer session.deinit();
    try session.selectModelNamed("First-1B");
    const one = counting.allocated_bytes - counting.freed_bytes;
    for (0..6) |i| {
        const name = if (i % 2 == 0) "Other-2B" else "Third-3B";
        try session.selectModelNamed(name);
        try std.testing.expectEqualStrings(name, session.engine.model);
        // A probe that names no model leaves the title on this one.
        session.adoptHelloModelName();
        try std.testing.expectEqualStrings(name, session.engine.model);
        try std.testing.expectEqualStrings(name, session.selection.current().?.name);
        try std.testing.expectEqual(one, counting.allocated_bytes - counting.freed_bytes);
    }
    // Neither a name nobody has nor one two files answer to is a choice.
    try std.testing.expectError(error.ModelNotFound, session.selectModelNamed("Fourth"));
    try std.testing.expectEqualStrings("Third-3B", session.engine.model);
    try std.testing.expectEqual(one, counting.allocated_bytes - counting.freed_bytes);
}

const Picker = struct {
    fn last(models: []const model_catalog.Model) anyerror!usize {
        return models.len - 1;
    }

    fn cancel(_: []const model_catalog.Model) anyerror!usize {
        return error.SelectionCancelled;
    }
};

test "a cancelled model picker changes nothing" {
    const io = SelectTest.failing_io.spawnAfter(&.{
        SelectTest.slot("/alpha/Other-2B-Q4_0.gguf"), SelectTest.hashed,
        SelectTest.slot("/beta/Other-2B-Q4_0.gguf"),  SelectTest.hashed,
        SelectTest.no_answer,
    }, error.FileNotFound);
    var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var fixture: SelectTest = undefined;
    try fixture.init(io, counting.allocator(), 3);
    defer fixture.deinit();
    const session = &fixture.session;

    // Cancelled before anything was ever chosen.
    try std.testing.expect(!session.selectModelWith(Picker.cancel));
    try std.testing.expectEqualStrings("model selection cancelled", session.ui.currentFlash().?);
    try std.testing.expect(session.selection.current() == null);
    try std.testing.expect(!session.model_sync_required);
    try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);

    try std.testing.expect(session.selectModelWith(Picker.last));
    const held = counting.allocated_bytes - counting.freed_bytes;
    try std.testing.expect(!session.selectModelWith(Picker.cancel));
    try fixture.expectRunning("Other-2B");
    try fixture.expectChosen("Other-2B");
    try std.testing.expect(session.hasRunModel());
    try std.testing.expectEqual(held, counting.allocated_bytes - counting.freed_bytes);

    // Cancelled while another choice waits for a retry: it still does.
    try std.testing.expectError(error.ModelSyncFailed, fixture.choose("First-1B"));
    try std.testing.expect(!session.selectModelWith(Picker.cancel));
    try fixture.expectRunning("Other-2B");
    try fixture.expectChosen("First-1B");
    try std.testing.expect(session.model_sync_required);
}

test "new devices take over the running and the requested model, each freed once" {
    const io = SelectTest.failing_io.spawnAfter(&.{
        SelectTest.slot("/alpha/First-1B-Q4_0.gguf"), SelectTest.hashed,
        SelectTest.slot("/beta/First-1B-Q4_0.gguf"),  SelectTest.hashed,
        SelectTest.no_answer,
            // Beta alone takes the requested model after the change.
                                SelectTest.slot("/beta/Other-2B-Q4_0.gguf"),
        SelectTest.hashed,
    }, error.FileNotFound);
    var fixture: SelectTest = undefined;
    try fixture.init(io, std.testing.allocator, 3);
    defer fixture.deinit();
    const session = &fixture.session;
    try fixture.choose("First-1B");
    try std.testing.expectError(error.ModelSyncFailed, fixture.choose("Other-2B"));

    // This Mac first, beta kept with the path it has, alpha gone.
    var peers = [_]Peer{.{ .label = "beta", .endpoint = "ssh:beta:/srv/zzz" }};
    const targets = SelectTest.targets[1..];
    var paths: [model_sync.max_targets][]const u8 = @splat("");
    paths[1] = session.model_paths[2];
    session.replaceDevices("tcp:7779", &peers, targets, paths, @splat(.{}), @splat(false));
    try std.testing.expectEqualStrings("/beta/First-1B-Q4_0.gguf", session.model_paths[1]);
    try std.testing.expectEqualStrings("First-1B", session.engine.model);
    try std.testing.expect(std.mem.endsWith(u8, session.engine_model, "/First-1B-Q4_0.gguf"));
    try fixture.expectChosen("Other-2B");
    try std.testing.expect(session.model_sync_required);

    const beta = try RunTest.connectPhone(&peers[0]);
    defer net.close(beta);
    var painter: Session.SyncPainter = .{};
    try session.applyModel(session.planSinks(), session.selection.current().?, &painter);
    try std.testing.expectEqualStrings("/beta/Other-2B-Q4_0.gguf", session.model_paths[1]);
    try std.testing.expectEqualStrings("Other-2B", session.engine.model);
    // A probe that names no model leaves the title on this one.
    session.adoptHelloModelName();
    try std.testing.expectEqualStrings("Other-2B", session.engine.model);
    try std.testing.expect(std.mem.endsWith(u8, session.engine_model, "/Other-2B-Q4_0.gguf"));
    try fixture.expectSpec(beta, "/beta/Other-2B-Q4_0.gguf", false);

    // Once more with nothing pending, and only strings that are still owned.
    session.replaceDevices("tcp:7779", &.{}, targets[0..1], @splat(""), @splat(.{}), @splat(false));
    try std.testing.expectEqualStrings("", session.launch_options.engine_model);
    try std.testing.expectEqualStrings("Other-2B", session.engine.model);
    try fixture.expectChosen("Other-2B");
}

test "an SSH device stays one row while it reconnects" {
    // No target id: the host, which is what discovery names the machine.
    try std.testing.expectEqualStrings(
        "ssh:bench@board.example",
        Session.deviceId("ssh:bench@board.example:/home/bench/.cache/zzzbench/zzz-1a2b3c4d5e6f"),
    );
    try std.testing.expectEqualStrings("tcp:9200", Session.deviceId("tcp:9200"));
    // A Linux row on screen matches the row a fresh scan produces.
    const current = [_]device.Candidate{
        .{ .platform = .linux, .id = "ssh:pi", .name = "Pi", .transport = "ssh", .endpoint = "ssh:pi:/srv/zzz" },
    };
    const discovered: device.Candidate = .{ .platform = .linux, .id = "ssh:pi", .name = "Raspberry Pi 5", .transport = "ssh" };
    try std.testing.expectEqual(@as(?usize, 0), device_comparison.find(&current, discovered));
}

test "an SSH primary never falls back to this Mac's runner" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var engine_fixture = try RunTest.engineFixture();
    defer engine_fixture.deinit();
    // A Pi-only dashboard on a Mac that has its own engine and a model set.
    var session = Session.init(.{
        .endpoint = "ssh:pi:/home/pi/.cache/zzzbench/zzz-1a2b3c4d5e6f",
        .engine_bin = engine_fixture.path,
        .engine_model = RunTest.model.path,
    }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    const plan = session.planSinks();
    try std.testing.expectEqual(@as(usize, 0), plan.len);
    try std.testing.expectEqualStrings(ssh_model_refusal, plan.refusal.?);
    // `r` must not run the model here and label the numbers as the Pi's.
    session.startRun();
    try std.testing.expect(!session.runner.isRunning());
}

test "a disconnected SSH host from discovery is prepared again, a manual SSH endpoint is not" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{
        .{ .label = "pi", .endpoint = "ssh:pi:/home/pi/.cache/zzzbench/zzz-1a2b3c4d5e6f" },
        .{ .label = "example", .endpoint = "ssh:example:/srv/zzz" },
    };
    const targets = [_]model_sync.Target{
        .{ .kind = .host, .id = "localhost" },
        // Staged by setup: it names the host to stage again.
        .{ .kind = .ssh, .id = "ssh:pi" },
        // Typed by hand with its own directory: only reconnected.
        .{ .kind = .ssh },
    };
    var session = Session.init(.{ .multi = .race }, &peers, &targets, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    try std.testing.expect(session.needsPreparing(1));
    try std.testing.expect(!session.needsPreparing(2));
    // Either way, models go to the directory the endpoint names.
    const typed = session.syncTarget(.{ .target = targets[2], .socket = 2 });
    try std.testing.expectEqual(model_sync.Kind.ssh, typed.kind);
    try std.testing.expectEqualStrings("ssh:example", typed.id);
    try std.testing.expectEqualStrings("ssh:example:/srv/zzz", typed.endpoint);
    const staged = session.syncTarget(.{ .target = targets[1], .socket = 1 });
    try std.testing.expectEqualStrings("ssh:pi:/home/pi/.cache/zzzbench/zzz-1a2b3c4d5e6f", staged.endpoint);
}
