//! Orchestrates discovery selection and transport preparation, then
//! composes the result with explicit/manual endpoints for the existing
//! dashboard session shape.

const std = @import("std");

const cli = @import("../cli.zig");
const picker = @import("../device_picker.zig");
const device_comparison = @import("../device_comparison.zig");
const Peer = @import("../peer.zig").Peer;
const bootstrap_android = @import("bootstrap_android.zig");
const bootstrap_ssh = @import("bootstrap_ssh.zig");
const ssh_discovery = @import("ssh.zig");
const ssh_checks = @import("ssh_checks.zig");
const ssh_config = @import("ssh_config.zig");
const host_probe = @import("host_probe.zig");
const catalog = @import("catalog.zig");
const device = @import("device.zig");
const model_sync = @import("../model_sync.zig");
const ssh_login = @import("../ssh_login.zig");
const ssh_transport = @import("../ssh_transport.zig");
const tty = @import("../tty.zig");

/// What `run` opened. Its strings are the command line's or `run`'s `arena`'s.
pub const Result = struct {
    endpoint: []const u8,
    peer_count: usize,
    discovered_count: usize,
    bootstrapped_count: usize,
    model_targets: [picker.max_selected]model_sync.Target,
    model_target_count: usize,
};

/// One device ready to connect to. Borrows its strings from whoever listed it.
pub const Target = struct {
    label: []const u8,
    endpoint: []const u8,
    model: model_sync.Target = .{ .kind = .unsupported },
};

/// `endpoint` and `probes` are the ones typed on the command line. The peers
/// written to `peer_buf` borrow their strings as the result does.
pub fn run(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    workspace_path: []const u8,
    discovery: cli.Discovery,
    endpoint: ?[]const u8,
    probes: []const cli.Probe,
    peer_buf: []Peer,
    ssh_hosts: []const []const u8,
    config_hosts: []const ssh_config.Host,
) !Result {
    var search_status = picker.SearchStatus.begin(searchScope(discovery.platform, ssh_hosts.len + config_hosts.len > 0));
    defer search_status.clear();
    const inventory = try catalog.scan(gpa, arena, io, catalogFilter(discovery.platform), ssh_hosts, config_hosts);
    const candidates = inventory.candidates;
    search_status.clear();
    // Without a picker, or once it has closed, this is where it can be read.
    const notice = inventory.unlisted.notice();
    if (notice) |text| tty.diag("zzzbench: {s}\n", .{text});
    if (candidates.len == 0 and !allowsEmptyDiscovery(endpoint, probes)) return error.NoDevices;
    var checks = try ssh_checks.Checks.init(gpa, arena, io, candidates);
    // No check outlives the picker: preparing a host starts its own ssh.
    defer checks.finish(candidates);
    const picked: picker.Selection = if (candidates.len == 0)
        .{}
    else if (discovery.devices.len > 0)
        try selectNamed(&checks, arena, candidates, discovery.devices)
    else if (discovery.select_all)
        picker.selectAll(candidates)
    else
        try picker.interactive(arena, candidates, .{ .expanded = discovery.platform == .linux, .checks = &checks, .notice = notice });
    checks.finish(candidates);
    // The local runner writes the primary's results. Use the same ordering
    // at startup as the dashboard's device picker, even with phone-first IDs.
    const selection = device_comparison.hostFirst(candidates, picked);
    const total_targets = targetCount(selection.len, probes.len, endpoint != null);
    if (total_targets > picker.max_selected) return error.TooManyDevices;
    if (discovery.select_all and candidates.len > picker.max_selected) {
        tty.diag(
            "zzzbench: {d} devices found; --all uses the first {d} (dashboard limit)\n",
            .{ candidates.len, picker.max_selected },
        );
    }

    var prepared: [picker.max_selected]Target = undefined;
    var prepared_len: usize = 0;
    var bootstrapped: usize = 0;
    const foreign = foreignProbePolicy(
        discovery.replace_probe,
        std.c.isatty(std.posix.STDIN_FILENO) != 0 and std.c.isatty(std.posix.STDERR_FILENO) != 0,
    );
    for (selection.indices[0..selection.len]) |index| {
        const candidate = candidates[index];
        const target = prepareCandidate(
            gpa,
            arena,
            io,
            workspace_path,
            candidate,
            &bootstrapped,
            foreign,
        ) catch |err| {
            // Ctrl-C at ssh's prompt skips that host; the rest still run.
            if (err == error.SshLoginCancelled and selection.len > 1) continue;
            return err;
        };
        prepared[prepared_len] = target;
        prepared_len += 1;
    }
    if (prepared_len == 0 and selection.len > 0 and !allowsEmptyDiscovery(endpoint, probes)) return error.NoDevicesSelected;

    var manual: [cli.max_peers]Target = undefined;
    for (probes, manual[0..probes.len]) |probe, *target| {
        target.* = .{ .label = probe.label, .endpoint = probe.endpoint };
    }
    const assembled = try compose(
        if (endpoint) |typed| .{ .label = "primary", .endpoint = typed } else null,
        prepared[0..prepared_len],
        manual[0..probes.len],
        peer_buf,
    );
    return .{
        .endpoint = assembled.endpoint,
        .peer_count = assembled.peer_count,
        .discovered_count = prepared_len,
        .bootstrapped_count = bootstrapped,
        .model_targets = assembled.model_targets,
        .model_target_count = assembled.model_target_count,
    };
}

/// `--devices`: the SSH config hosts it names are asked what they are first
/// — nothing else asks them before a picker opens their group — and then the
/// ids are matched as before.
fn selectNamed(
    checks: *ssh_checks.Checks,
    arena: std.mem.Allocator,
    candidates: []device.Candidate,
    csv: []const u8,
) !picker.Selection {
    var named: std.ArrayListUnmanaged(usize) = .empty;
    var ids = std.mem.splitScalar(u8, csv, ',');
    while (ids.next()) |raw| {
        const id = std.mem.trim(u8, raw, " \t\r\n");
        for (candidates, 0..) |candidate, index| {
            if (candidate.source == .ssh_config and std.mem.eql(u8, candidate.id, id)) try named.append(arena, index);
        }
    }
    checks.runNow(candidates, named.items);
    for (named.items) |index| {
        const candidate = candidates[index];
        if (candidate.selectable) continue;
        tty.diag("zzzbench: {f}: {f}{s}{f}\n", .{
            tty.safe(candidate.id),
            tty.safe(candidate.transport_state),
            if (candidate.detail.len > 0) " — " else "",
            tty.safe(candidate.detail),
        });
    }
    return picker.selectByIds(candidates, csv);
}

/// Startup runs in the operator's normal terminal, so a foreign probe
/// can be asked about there. Without one — a script, CI —
/// nobody can answer, and the safe answer is to leave it running.
pub fn foreignProbePolicy(replace_probe: bool, interactive: bool) bootstrap_android.ForeignProbe {
    if (replace_probe) return .replace;
    return if (interactive) .ask else .refuse;
}

test "a foreign probe is stopped only when someone said so" {
    try std.testing.expectEqual(bootstrap_android.ForeignProbe.replace, foreignProbePolicy(true, false));
    try std.testing.expectEqual(bootstrap_android.ForeignProbe.replace, foreignProbePolicy(true, true));
    try std.testing.expectEqual(bootstrap_android.ForeignProbe.ask, foreignProbePolicy(false, true));
    try std.testing.expectEqual(bootstrap_android.ForeignProbe.refuse, foreignProbePolicy(false, false));
}

fn allowsEmptyDiscovery(endpoint: ?[]const u8, probes: []const cli.Probe) bool {
    return endpoint != null or probes.len > 0;
}

/// Where the search looks, as the status line says it. Static.
pub fn searchScope(filter: cli.PlatformFilter, has_ssh_hosts: bool) []const u8 {
    return switch (filter) {
        .all => if (has_ssh_hosts) "Android · iOS · SSH hosts · this Mac" else "Android · iOS · this Mac",
        .android => "Android",
        .ios => "iOS",
        .host => "this Mac",
        .linux => "SSH hosts",
    };
}

fn targetCount(discovered: usize, manual: usize, has_explicit_primary: bool) usize {
    return discovered + manual + @intFromBool(has_explicit_primary);
}

/// Get `candidate` ready to connect to. The result borrows its strings; an
/// endpoint made here is `arena`'s.
pub fn prepareCandidate(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    workspace_path: []const u8,
    candidate: device.Candidate,
    bootstrapped: *usize,
    foreign: bootstrap_android.ForeignProbe,
) !Target {
    switch (candidate.platform) {
        .host => {
            try host_probe.prepare(gpa, arena, io, candidate.endpoint);
            return .{
                .label = candidate.name,
                .endpoint = candidate.endpoint,
                .model = .{ .kind = .host, .id = candidate.id },
            };
        },
        .ios => {
            if (candidate.probe_state != .live) {
                tty.diag(
                    "zzzbench: {f} probe app is not reachable; launch it on the unlocked device\n",
                    .{tty.safe(candidate.name)},
                );
            }
            return .{ .label = candidate.name, .endpoint = candidate.endpoint };
        },
        .linux => {
            try readyForSsh(gpa, arena, io, candidate);
            tty.diag("zzzbench: preparing {f} ({f}) via ssh\n", .{ tty.safe(candidate.name), tty.safe(candidate.id) });
            const result = try bootstrap_ssh.prepare(gpa, arena, io, workspace_path, ssh_discovery.hostOf(candidate.id));
            if (result.bootstrapped) bootstrapped.* += 1;
            // `ssh:HOST` as the id keeps this device one row when
            // discovery finds it again, and has it staged again if it
            // drops off. Models sync to that host.
            return .{
                .label = candidate.name,
                .endpoint = result.endpoint,
                .model = .{ .kind = .ssh, .id = candidate.id },
            };
        },
        .android => {},
    }
    tty.diag("zzzbench: preparing {f} ({f}) via adb\n", .{ tty.safe(candidate.name), tty.safe(candidate.id) });
    const result = try bootstrap_android.prepare(
        gpa,
        arena,
        io,
        workspace_path,
        candidate.id,
        foreign,
    );
    if (result.bootstrapped) bootstrapped.* += 1;
    return .{
        .label = candidate.name,
        .endpoint = result.endpoint,
        .model = .{ .kind = .android, .id = candidate.id },
    };
}

/// Before anything is staged on an SSH host: one listed but never asked
/// what it is (it sits behind a ProxyCommand) is asked now, here in the
/// terminal; and one that wants a password or a new host key confirmed is
/// logged in to (`ssh_login`), so everything after rides that login.
fn readyForSsh(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, candidate: device.Candidate) !void {
    const host = ssh_discovery.hostOf(candidate.id);
    var state = candidate.transport_state;
    if (candidate.unchecked() and ssh_login.state(host) != .live) {
        const result = try ssh_discovery.check(gpa, arena, io, host, .{});
        state = result.state;
        if (!result.selectable) {
            tty.diag("zzzbench: {f}: {f}{s}{f}\n", .{
                tty.safe(candidate.name),
                tty.safe(state),
                if (result.detail.len > 0) " — " else "",
                tty.safe(result.detail),
            });
            return error.DeviceUnavailable;
        }
    }
    if (ssh_transport.Failure.isLoginState(state)) try ssh_login.ensure(gpa, io, host, candidate.name, candidate.address);
}

/// A host typed as `ssh:HOST` or `ssh:HOST:DIR`, before anything uses it:
/// asked what it is, and logged in to when it wants a password or a new host
/// key confirmed. Any other answer is left to the staging or session that
/// follows, which reports it as it always has.
pub fn readyForTypedSsh(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, host: []const u8) !void {
    if (ssh_login.state(host) == .live) return;
    const result = try ssh_discovery.check(gpa, arena, io, host, .{});
    if (ssh_transport.Failure.isLoginState(result.state)) try ssh_login.ensure(gpa, io, host, host, "");
}

pub fn catalogFilter(filter: cli.PlatformFilter) catalog.Filter {
    return switch (filter) {
        .all => .all,
        .android => .android,
        .ios => .ios,
        .host => .host,
        .linux => .linux,
    };
}

const Composed = struct {
    endpoint: []const u8,
    peer_count: usize,
    model_targets: [picker.max_selected]model_sync.Target = @splat(.{ .kind = .unsupported }),
    model_target_count: usize = 0,
};

fn compose(explicit: ?Target, discovered: []const Target, manual: []const Target, peers: []Peer) !Composed {
    var endpoint: []const u8 = "";
    var model_targets: [picker.max_selected]model_sync.Target = @splat(.{ .kind = .unsupported });
    var model_target_count: usize = 0;
    var next_discovered: usize = 0;
    var next_manual: usize = 0;
    if (explicit) |target| {
        endpoint = target.endpoint;
        model_targets[model_target_count] = target.model;
        model_target_count += 1;
    } else if (discovered.len > 0) {
        endpoint = discovered[0].endpoint;
        model_targets[model_target_count] = discovered[0].model;
        model_target_count += 1;
        next_discovered = 1;
    } else if (manual.len > 0) {
        endpoint = manual[0].endpoint;
        model_targets[model_target_count] = manual[0].model;
        model_target_count += 1;
        next_manual = 1;
    } else {
        return error.NoDevices;
    }

    var peer_count: usize = 0;
    for (discovered[next_discovered..]) |target| {
        if (peer_count == peers.len) return error.TooManyDevices;
        peers[peer_count] = .{ .label = target.label, .endpoint = target.endpoint };
        peer_count += 1;
        model_targets[model_target_count] = target.model;
        model_target_count += 1;
    }
    for (manual[next_manual..]) |target| {
        if (peer_count == peers.len) return error.TooManyDevices;
        peers[peer_count] = .{ .label = target.label, .endpoint = target.endpoint };
        peer_count += 1;
        model_targets[model_target_count] = target.model;
        model_target_count += 1;
    }
    return .{
        .endpoint = endpoint,
        .peer_count = peer_count,
        .model_targets = model_targets,
        .model_target_count = model_target_count,
    };
}

test "a host from the SSH config cannot reach the terminal as a command" {
    const failing_io = @import("../failing_io.zig");
    const Stderr = @import("../stand_in.zig").Stderr;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const id = "ssh:example-pi\u{9b}2J";
    var candidates = [_]device.Candidate{
        .{ .platform = .linux, .id = id, .name = "example-pi", .transport = "ssh", .transport_state = device.state_unchecked, .source = .ssh_config },
    };
    ssh_transport.setClient(.{ .path = "/usr/bin/ssh", .failure = null });
    defer ssh_transport.setClient(.{});
    const io = failing_io.spawnAfter(&.{"exit 1"}, error.OutOfMemory);
    var checks = try ssh_checks.Checks.init(std.testing.allocator, arena.allocator(), io, &candidates);
    defer checks.finish(&candidates);
    var stderr: Stderr = try .begin();
    defer stderr.deinit();
    try std.testing.expectError(error.DeviceUnavailable, selectNamed(&checks, arena.allocator(), &candidates, id));
    try std.testing.expectEqualStrings("zzzbench: ssh:example-pi?2J: remote-error\n", try stderr.take());
}

test "discovered primary and manual peers compose in order" {
    var peers: [cli.max_peers]Peer = undefined;
    const result = try compose(null, &.{
        .{ .label = "pixel", .endpoint = "tcp:1" },
        .{ .label = "iphone", .endpoint = "tcp:2" },
    }, &.{.{ .label = "pi", .endpoint = "tcp:3" }}, &peers);
    try std.testing.expectEqualStrings("tcp:1", result.endpoint);
    try std.testing.expectEqual(@as(usize, 2), result.peer_count);
    try std.testing.expectEqualStrings("iphone", peers[0].label);
    try std.testing.expectEqualStrings("pi", peers[1].label);
}

test "explicit endpoint remains primary when auto discovery is mixed in" {
    var peers: [cli.max_peers]Peer = undefined;
    const result = try compose(
        .{ .label = "primary", .endpoint = "tcp:9000" },
        &.{.{ .label = "pixel", .endpoint = "tcp:1" }},
        &.{},
        &peers,
    );
    try std.testing.expectEqualStrings("tcp:9000", result.endpoint);
    try std.testing.expectEqualStrings("pixel", peers[0].label);
}

test "explicit endpoint survives empty discovery" {
    var peers: [cli.max_peers]Peer = undefined;
    const result = try compose(
        .{ .label = "primary", .endpoint = "tcp:9000" },
        &.{},
        &.{},
        &peers,
    );
    try std.testing.expectEqualStrings("tcp:9000", result.endpoint);
    try std.testing.expectEqual(@as(usize, 0), result.peer_count);
}

test "manual peer becomes primary when discovery is empty" {
    var peers: [cli.max_peers]Peer = undefined;
    const result = try compose(
        null,
        &.{},
        &.{
            .{ .label = "pi", .endpoint = "tcp:3" },
            .{ .label = "lab", .endpoint = "tcp:4" },
        },
        &peers,
    );
    try std.testing.expectEqualStrings("tcp:3", result.endpoint);
    try std.testing.expectEqual(@as(usize, 1), result.peer_count);
    try std.testing.expectEqualStrings("lab", peers[0].label);
}

test "manual targets allow an empty discovery result" {
    try std.testing.expect(!allowsEmptyDiscovery(null, &.{}));
    try std.testing.expect(allowsEmptyDiscovery("tcp:9000", &.{}));
    try std.testing.expect(allowsEmptyDiscovery(null, &.{.{ .label = "pi", .endpoint = "tcp:3" }}));
}

test "composition rejects more targets than the dashboard can render" {
    var peers: [1]Peer = undefined;
    try std.testing.expectError(error.TooManyDevices, compose(
        .{ .label = "primary", .endpoint = "tcp:0" },
        &.{
            .{ .label = "one", .endpoint = "tcp:1" },
            .{ .label = "two", .endpoint = "tcp:2" },
        },
        &.{},
        &peers,
    ));
}

test "preflight target count includes an explicit primary" {
    try std.testing.expectEqual(@as(usize, 5), targetCount(3, 1, true));
    try std.testing.expectEqual(@as(usize, 4), targetCount(3, 1, false));
}

/// `ssh:HOST` names a host and nothing staged on it yet: bootstrap it and
/// return the `ssh:HOST:DIR` it produced, in `arena`. Any other endpoint is
/// returned as it is.
pub fn resolveSshEndpoint(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    workspace_path: []const u8,
    endpoint: []const u8,
) ![]const u8 {
    // A typed host is asked nothing before here: log in first when it
    // wants a password or a new host key confirmed (`ssh_login`).
    if (ssh_transport.isSsh(endpoint)) {
        const named = ssh_transport.bareHost(endpoint) orelse if (ssh_transport.parse(endpoint)) |ep| ep.host else |_| null;
        if (named) |host| try readyForTypedSsh(gpa, arena, io, host);
    }
    const host = ssh_transport.bareHost(endpoint) orelse return endpoint;
    tty.diag("zzzbench: preparing {f} via ssh\n", .{tty.safe(host)});
    const prepared = try bootstrap_ssh.prepare(gpa, arena, io, workspace_path, host);
    return prepared.endpoint;
}
