//! zzzbench — TUI bench client.
//!
//! Connects to one or more `zzzprobe` telemetry daemons, renders a
//! live dashboard, and can ask each probe (or a host-local binary) to
//! run a benchmark.
//!
//! This file is the process: what has to happen before anything else, then
//! the command line and one switch over the command it asks for. A command
//! returns the status the process ends with; none of them exits.
//!
//! Structure:
//!   cli.zig            argument parsing
//!   dashboard_command.zig  the dashboard, from the command line to a session
//!   session/           a running dashboard (see session/session.zig)
//!   compare_command.zig  headless `compare` and the dashboard's `--vs`
//!   list_command.zig   `devices`, `models` and `engines`
//!   open_devices.zig   the devices a command line names or discovers
//!   host_engine.zig    the engine this computer runs
//!   ssh_check.zig      `ssh check`, the SSH lifecycle check
//!   probe_test.zig     --probe-test wire diagnostic
//!   logos_preview.zig  --logos artwork availability
//!   wire.zig           socket plumbing + frame extraction
//!   discovery/         finding devices and setting up their probes
//!   ui/                everything that draws (see ui/dashboard.zig)
//!   tuiz package      the reusable terminal toolkit ui/ draws with
//!
//! Run:
//!   # terminal A:
//!   /absolute/path/to/zzzprobe /tmp/zzzprobe.sock
//!   # terminal B:
//!   zig build zzzbench -- /tmp/zzzprobe.sock

const std = @import("std");

const cli = @import("cli.zig");
const compare_command = @import("compare_command.zig");
const dashboard_command = @import("dashboard_command.zig");
const host_engine = @import("host_engine.zig");
const list_command = @import("list_command.zig");
const logos_preview = @import("logos_preview.zig");
const open_devices = @import("open_devices.zig");
const probe_test = @import("probe_test.zig");
const ssh_askpass = @import("ssh_askpass.zig");
const ssh_check = @import("ssh_check.zig");
const ssh_check_worker = @import("ssh_check_worker.zig");
const ssh_client = @import("ssh_client.zig");
const ssh_login = @import("ssh_login.zig");
const ssh_transport = @import("ssh_transport.zig");
const tty = @import("tty.zig");
const Peer = @import("peer.zig").Peer;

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
            tty.diag("zzzbench SSH check worker: {s}\n", .{@errorName(err)});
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
        .logos => showLogos(init.io),
        .dashboard => |wanted| if (findSsh(init)) dashboard_command.run(init, argv0, wanted) else .setup,
        // `--vs` on the dashboard is the same coordinator with a screen in
        // front of it, not a second implementation.
        .comparison_screen => |wanted| compareEngines(init, argv0, wanted, .screen),
        .compare => |wanted| compareEngines(init, argv0, wanted.comparison, if (wanted.json) .json else .table),
        .devices => |list| if (findSsh(init)) list_command.devices(init, list) else .setup,
        .models => |list| list_command.models(init, list),
        .engines => |list| list_command.engines(init, list),
        .ssh_check => |check| checkSsh(init, check),
        .probe_test => |targets| testProbes(init, targets),
    };
}

fn printUsage(io: std.Io) !cli.ExitStatus {
    var stdout_buf: [1024]u8 = undefined;
    var stdout = tty.output(io, &stdout_buf);
    try stdout.interface.writeAll(cli.usage);
    try stdout.interface.flush();
    return .success;
}

fn showLogos(io: std.Io) cli.ExitStatus {
    logos_preview.run(io) catch |e| {
        tty.diag("zzzbench --logos: {s}\n", .{@errorName(e)});
        return .setup;
    };
    return .success;
}

fn checkSsh(init: std.process.Init, check: cli.SshCheck) cli.ExitStatus {
    if (!findSsh(init)) return .setup;
    // Exit 1 is reserved for a failed lifecycle assertion; a check that
    // could not finish is incomplete.
    const code = ssh_check.run(init, check.host, check.json) catch |err| {
        tty.diag("zzzbench ssh check: {s}\n", .{@errorName(err)});
        return .setup;
    };
    return .fromCode(code);
}

fn testProbes(init: std.process.Init, targets: cli.ProbeTest) !cli.ExitStatus {
    if (!findSsh(init)) return .setup;
    const workspace_path = try std.process.currentPathAlloc(init.io, init.gpa);
    defer init.gpa.free(workspace_path);
    var peer_buf: [cli.max_peers]Peer = undefined;
    const opened = open_devices.open(init, workspace_path, targets.endpoint, targets.probes.slice(), targets.discovery, &peer_buf) catch |err| {
        open_devices.reportError(err, open_devices.namedDevices(targets.discovery));
        return open_devices.failureStatus(err);
    };
    const passed = probe_test.run(opened.endpoint, peer_buf[0..opened.peer_count]) catch |err| {
        tty.diag("zzzbench probe-test: {s}\n", .{@errorName(err)});
        return .setup;
    };
    return if (passed) .success else .failed;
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
    const engine = host_engine.find(init, argv0, workspace_path, wanted.engine_bin) orelse return .setup;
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

/// The one `ssh` every host is reached with, looked up once. False when the
/// lookup itself failed, which it has reported; a missing or unusable client
/// is reported by what needs it.
fn findSsh(init: std.process.Init) bool {
    const client = ssh_client.Client.init(init.arena.allocator(), init.io, init.environ_map.get("PATH")) catch |err| {
        tty.diag("zzzbench: ssh lookup failed: {s}\n", .{@errorName(err)});
        return false;
    };
    ssh_transport.setClient(client);
    return true;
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
