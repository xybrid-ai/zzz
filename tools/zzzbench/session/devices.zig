//! Changing the devices of a running session, and logging in again to those
//! an SSH login has ended for.
//!
//! New devices are set up while the old ones are still connected, and the
//! session is started over in place only once all of them are ready.

const std = @import("std");
const proto = @import("proto");
const time_compat = @import("time_compat");

const catalog = @import("../discovery/catalog.zig");
const device = @import("../discovery/device.zig");
const device_comparison = @import("../device_comparison.zig");
const device_picker = @import("../device_picker.zig");
const device_set = @import("device_set.zig");
const discovery_setup = @import("../discovery/setup.zig");
const host_probe = @import("../discovery/host_probe.zig");
const model_sync = @import("../model_sync.zig");
const models = @import("models.zig");
const ssh_checks = @import("../discovery/ssh_checks.zig");
const ssh_config = @import("../discovery/ssh_config.zig");
const ssh_discovery = @import("../discovery/ssh.zig");
const ssh_login = @import("../ssh_login.zig");
const ssh_transport = @import("../ssh_transport.zig");
const wire = @import("../wire.zig");
const Peer = @import("../peer.zig").Peer;
const Session = @import("session.zig").Session;

/// Say, every few seconds while it lasts, that a login has ended and
/// how to renew it. True when the frame changed.
pub fn remindLogin(session: *Session) bool {
    const now_ns = time_compat.nanoTimestamp();
    if (now_ns < session.login_reminder_at_ns) return false;
    const host = session.devices.endedLogin() orelse return false;
    session.ui.flashFmt("{s}: the SSH login ended — press l to log in again", .{host});
    session.login_reminder_at_ns = now_ns + 8 * std.time.ns_per_s;
    return true;
}

/// `l`: log in again to each SSH host whose login has ended, and
/// reconnect its devices at once rather than at their next backoff.
pub fn loginAgain(session: *Session) void {
    if (session.devices.endedLogin() == null) {
        session.ui.flash("no SSH login to renew");
        return;
    }
    for (0..session.devices.count()) |index| {
        const ep = ssh_transport.parse(session.devices.endpointFor(index)) catch continue;
        if (ssh_login.state(ep.host) != .gone) continue;
        ssh_login.ensure(session.allocator, session.io, ep.host, ep.host, "") catch |err| {
            session.ui.flashFmt("{s}: login {s}", .{ ep.host, if (err == error.SshLoginCancelled) "cancelled" else "failed" });
            continue;
        };
        session.devices.retryNow(index);
    }
    session.login_reminder_at_ns = 0;
}

/// `c`: choose the devices anew. Every one chosen is set up, then the session
/// starts over on them.
pub fn change(session: *Session) void {
    if (session.isAnyRunning()) {
        session.ui.flash("finish the current benchmark before changing devices");
        return;
    }
    choose(session) catch |err| {
        if (err == error.SelectionCancelled) {
            session.ui.flash("device selection cancelled");
        } else if (err == error.IncompatibleProbeRunning) {
            // The pid and kill command went to stderr, which this
            // screen has already drawn over, so the flash has to
            // carry the way out on its own.
            session.ui.flash(if (session.launchDiscovery().replace_probe)
                "another probe still holds the Android port — stop it on the device and retry"
            else
                "another workspace's probe holds the Android port — relaunch with --replace-probe to stop it");
        } else if (host_probe.flash(err)) |message| {
            // This Mac's probe: the same, for the processes and the
            // log that went to stderr.
            session.ui.flash(message);
        } else {
            session.ui.flashFmt("device comparison setup failed: {s}", .{@errorName(err)});
        }
    };
}

fn choose(session: *Session) !void {
    try device_picker.searching();
    // The candidate lists are needed until the selection is
    // installed or cancelled, and no longer.
    var scratch_state = std.heap.ArenaAllocator.init(session.allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const current = try currentCandidates(session, scratch);
    // The platforms this session was launched to look at. Devices
    // already on screen are merged in ahead of the scan, so the
    // filter narrows what can be added, never what is kept.
    const filter = discovery_setup.catalogFilter(session.launchDiscovery().platform);
    const ssh_hosts = try ssh_discovery.configuredHosts(session.allocator, scratch, session.io, session.home, session.config_home);
    const config_hosts = try ssh_config.hosts(session.allocator, scratch, session.io, session.home, session.config_home, ssh_hosts);
    const discovered = try catalog.scan(session.allocator, scratch, session.io, filter, ssh_hosts, config_hosts);
    const candidates = try device_comparison.merge(scratch, current, discovered.candidates);
    var initial: device_picker.Selection = .{};
    for (0..current.len) |index| try initial.append(index);
    var checks = try ssh_checks.Checks.init(session.allocator, scratch, session.io, candidates);
    // Before `scratch` goes: no check may outlive the rows it reports into.
    defer checks.finish(candidates);
    const picked = try device_picker.compare(scratch, candidates, initial, .{ .checks = &checks, .notice = discovered.unlisted.notice() });
    checks.finish(candidates);
    const selected = device_comparison.hostFirst(candidates, picked);
    try install(session, current, candidates, selected);
}

/// The session's devices as rows of the picker, in `arena`. An endpoint is
/// borrowed from the session.
fn currentCandidates(session: *const Session, arena: std.mem.Allocator) ![]device.Candidate {
    const current = try arena.alloc(device.Candidate, session.devices.count());
    for (current, 0..) |*candidate, index| {
        const target = session.devices.targetFor(index);
        const endpoint = session.devices.endpointFor(index);
        const hello = session.devices.helloFor(index);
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
            wire.isMacProbe(hello.?) and session.host_run.engine_bin.len > 0 and isLocalEndpoint(endpoint));
        candidate.* = .{
            .platform = platform,
            .id = if (local_runner) "localhost" else if (target.id.len > 0) target.id else device_set.deviceId(endpoint),
            // Hello labels point into buffers replaced at the transition.
            .name = try arena.dupe(u8, session.devices.labelFor(index)),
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

/// Prepare the devices in `selected` and change over to them. A cancelled or
/// failed setup leaves the session and its model as they were.
fn install(
    session: *Session,
    current: []const device.Candidate,
    candidates: []const device.Candidate,
    selected: device_picker.Selection,
) !void {
    // Prepare additions before closing live connections. Cancel or setup
    // failure leaves the original dashboard and its model intact.
    var set = try prepare(session, current, candidates, selected);
    // The selected model has to reach every device, and `planSinks`
    // will refuse this set. Finding that out after the swap traded
    // a working session for one where `r` and `m` both repeat the
    // refusal, with no way out but removing the device again.
    if (session.selection.current() != null and device_set.mixesModelSupport(set.targets)) {
        set.deinit();
        session.ui.flash("devices unchanged — a manual or iOS device cannot take the selected model");
        return;
    }
    // The session owns `set` from here: no error below this line may
    // release it.
    replace(session, set);
    session.connect() catch {
        session.scheduleReconnect();
        return;
    };
    session.devices.settlePeers(session.io);
    session.devices.adoptPeerCoreCounts();
    if (session.selection.current()) |model| {
        const plan = models.planSinks(session);
        if (plan.refusal) |why| {
            session.ui.flash(why);
            return;
        }
        var painter: models.SyncPainter = .{};
        try models.apply(session, plan, model, &painter);
    }
    session.ui.flash("split view ready — r runs all selected devices");
}

/// The devices in `selected`, set up but not connected: all of them are in the
/// result's own arena, which the caller owns. A kept device's model path is
/// not: it still belongs to the session's `selection`, which goes on to the
/// next session.
fn prepare(
    session: *Session,
    current: []const device.Candidate,
    candidates: []const device.Candidate,
    selected: device_picker.Selection,
) !device_set.DeviceSet {
    // Each device set gets an arena of its own, released when the
    // next one replaces it.
    var arena_state: std.heap.ArenaAllocator = .init(session.allocator);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    // A device new to the comparison shares its token counts and
    // kernel, so the columns stay comparable — but not the primary's
    // thread count. That is the primary's own core count, or the
    // operator's choice for it, and seeding a phone with it (pinned,
    // if the Mac's was edited) kept the phone from ever adopting its
    // own: a four-core device benched at t12 under a label saying
    // someone had asked for that. Only `--threads` pins everything.
    var seed = session.devices.policyFor(0);
    seed.threads = session.launch_options.workload.policy().threads;
    const targets = try arena.alloc(model_sync.Target, selected.len);
    var set: device_set.DeviceSet = .{
        .primary = .{ .endpoint = "" },
        .peers = try arena.alloc(Peer, selected.len - 1),
        .targets = targets,
        .policies = @splat(seed),
        .threads_pinned = @splat(session.launch_options.workload.threads != null),
    };
    var bootstrapped: usize = 0;
    for (selected.indices[0..selected.len], 0..) |choice, index| {
        const candidate = candidates[choice];
        const previous = device_comparison.find(current, candidate);
        const kept = if (previous) |old| !session.devices.needsPreparing(old) else false;
        if (!kept) try device_picker.preparing(candidate.name);
        const prepared: discovery_setup.Target = if (kept) .{
            .label = candidate.name,
            .endpoint = candidate.endpoint,
            .model = if (std.mem.eql(u8, candidate.id, "localhost"))
                .{ .kind = .host, .id = "localhost" }
            else
                session.devices.targetFor(previous.?),
        } else try discovery_setup.prepareCandidate(
            session.allocator,
            arena,
            session.io,
            session.workspace_path,
            candidate,
            &bootstrapped,
            // The dashboard owns the terminal, so there is no prompt
            // to ask a foreign probe's question in.
            if (session.launchDiscovery().replace_probe) .replace else .refuse,
        );
        // Copied, not borrowed: `candidate` lives in the caller's
        // scratch arena, and a kept device's strings in the set
        // this one is about to replace.
        targets[index] = .{ .kind = prepared.model.kind, .id = try arena.dupe(u8, prepared.model.id) };
        const label = try arena.dupe(u8, prepared.label);
        const endpoint = try arena.dupe(u8, prepared.endpoint);
        if (index == 0) set.primary.endpoint = endpoint else set.peers[index - 1] = .{ .label = label, .endpoint = endpoint };
        if (previous) |old| {
            set.model_paths[index] = session.devices.model_paths[old];
            set.policies[index] = session.devices.policies[old];
            set.threads_pinned[index] = session.devices.threads_pinned[old];
        }
    }
    set.arena = arena_state;
    return set;
}

/// Start the session over on `set`, which it takes, keeping the chosen model
/// and what the operator has set. Nothing of the old devices' figures is kept,
/// and the new ones are not connected yet.
fn replace(session: *Session, set: device_set.DeviceSet) void {
    var options = session.launch_options;
    options.endpoint = set.primary.endpoint;
    options.model = "";
    options.engine_bin = session.host_run.engine_bin;
    options.engine_model = if (set.targets[0].kind == .host) session.host_run.engine_model else "";
    options.workload.prompt = session.prompt;
    options.show_output = session.ui.show_output;
    options.multi = .race;
    const launch_model = session.launch_options.engine_model;
    // `set.model_paths` and `engine_model` may point into the selection, so
    // it is moved past `deinit` rather than copied.
    const selection = session.selection.take();
    // No live object is copied: close the old sockets and construct fresh
    // state in place, then connect only after its buffers are stable.
    session.deinit();
    session.* = Session.init(options, set.peers, set.targets, session.allocator, session.io, session.workspace_path, session.cache_root, session.environ);
    session.devices = set;
    session.selection = selection;
    session.model_sync_required = selection.current() != null;
    // The launch options outlast a selection: they name only what the
    // launching command owns.
    session.launch_options.engine_model = launch_model;
}

fn isLocalEndpoint(endpoint: []const u8) bool {
    if (!std.mem.startsWith(u8, endpoint, "tcp:")) return true;
    const parsed = wire.parseTcpEndpoint(endpoint) catch return false;
    return device_comparison.isLoopback(parsed.host);
}

const cli = @import("../cli.zig");
const engine_mod = @import("../engine.zig");
const failing_allocator = @import("../failing_allocator.zig");
const failing_io = @import("../failing_io.zig");
const net = @import("net_compat");
const test_support = @import("test_support.zig");
const RunPolicy = @import("../run_policy.zig").RunPolicy;
const RunTest = test_support.RunTest;
const SelectTest = test_support.SelectTest;

test "changing comparison devices clears stale results and preserves selected model and policies" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var old_peers = [_]Peer{.{ .label = "old", .endpoint = "tcp:8001" }};
    var session = Session.init(.{ .endpoint = "tcp:8000", .engine_model = "/models/shared.gguf" }, &old_peers, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    session.engine.tok_s = 99;
    session.tok_lane.push(99);
    session.devices.model_paths[0] = "/old-device/model.gguf";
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
    replace(&session, .{
        .primary = .{ .endpoint = "tcp:8002" },
        .peers = &new_peers,
        .targets = &targets,
        .policies = policies,
        .threads_pinned = @splat(true),
    });
    defer session.deinit();
    try std.testing.expectEqualStrings("tcp:8002", session.devices.primary.endpoint);
    try std.testing.expectEqualStrings("phone", session.devices.peers[0].label);
    try std.testing.expectEqual(cli.Multi.race, session.multi);
    try std.testing.expectEqual(@as(usize, 0), session.tok_lane.count);
    try std.testing.expectEqual(engine_mod.State.never_ran, session.engine.progress.state());
    try std.testing.expectEqualStrings("", session.devices.model_paths[0]);
    try std.testing.expectEqualStrings("/models/shared.gguf", session.selection.current().?.path);
    try std.testing.expectEqual(@as(u32, 2), session.devices.policies[1].threads);
    try std.testing.expect(session.devices.threads_pinned[1]);
    try std.testing.expect(!session.hasRunModel());
}

test "a device added to a comparison is not seeded with the primary's thread count" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    var session = Session.init(.{ .endpoint = "tcp:8000", .multi = .race, .workload = .{ .n_generate = 128 } }, &peers, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    // The operator moved the Mac's thread count in the params grid.
    session.devices.policies[0].threads = 12;
    session.devices.threads_pinned[0] = true;
    session.devices.policies[1].threads = 6;

    const current = try currentCandidates(&session, scratch.allocator());
    var both: device_picker.Selection = .{};
    try both.append(0);
    try both.append(1);
    var set = try prepare(&session, current, current, both);
    defer set.deinit();

    // Devices already in the comparison keep what they had...
    try std.testing.expectEqual(@as(u32, 12), set.policies[0].threads);
    try std.testing.expect(set.threads_pinned[0]);
    try std.testing.expectEqual(@as(u32, 6), set.policies[1].threads);
    try std.testing.expect(!set.threads_pinned[1]);
    // ...and a slot a new device would take starts from the launch
    // defaults, unpinned, so it can adopt its own core count — while
    // still sharing the token counts that make the columns comparable.
    try std.testing.expectEqual((cli.Workload{}).policy().threads, set.policies[2].threads);
    try std.testing.expect(!set.threads_pinned[2]);
    try std.testing.expectEqual(@as(u32, 128), set.policies[2].n_generate);
    // Owned by the set's arena, not borrowed from the devices it replaces.
    try std.testing.expectEqualStrings("tcp:8000", set.primary.endpoint);
    try std.testing.expect(set.primary.endpoint.ptr != session.devices.primary.endpoint.ptr);
    try std.testing.expectEqualStrings("phone", set.peers[0].label);
    try std.testing.expect(set.peers[0].label.ptr != peers[0].label.ptr);
}

fn prepareBoth(gpa: std.mem.Allocator, session: *Session, current: []const device.Candidate) !void {
    session.allocator = gpa;
    var both: device_picker.Selection = .{};
    try both.append(0);
    try both.append(1);
    var set = try prepare(session, current, current, both);
    defer set.deinit();
    try std.testing.expectEqualStrings("phone", set.peers[0].label);
}

test "a device set there is no memory for is given back whole, and the session keeps its own" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    var session = Session.init(.{ .endpoint = "tcp:8000", .multi = .race }, &peers, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    const current = try currentCandidates(&session, scratch.allocator());
    try failing_allocator.checkEach(prepareBoth, .{ &session, current });
    try std.testing.expectEqual(@as([*]Peer, &peers), session.devices.peers.ptr);
    try std.testing.expectEqualStrings("tcp:8000", session.devices.primary.endpoint);
    try std.testing.expectEqual(null, session.devices.arena);
}

test "a disconnected manual device is not mistaken for this Mac during comparison" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{ .endpoint = "tcp:8100", .engine_bin = "/host/engine" }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    const current = try currentCandidates(&session, scratch.allocator());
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
        session.devices.primary.sock_opt = fds[0];
        var hello: proto.Hello = .{ .platform = proto.platform_darwin };
        @memcpy(hello.source[0..source.len], source);
        session.devices.primary.hello_buf = std.mem.toBytes(hello);
        const current = try currentCandidates(&session, scratch.allocator());
        try std.testing.expectEqualStrings("localhost", current[0].id);
        try std.testing.expectEqualStrings("local", current[0].transport);
    }
}

test "new devices take over the running and the requested model, each freed once" {
    const io = failing_io.spawnAfter(&.{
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
    paths[1] = session.devices.model_paths[2];
    replace(session, .{
        .primary = .{ .endpoint = "tcp:7779" },
        .peers = &peers,
        .targets = targets,
        .model_paths = paths,
        .policies = @splat(.{}),
        .threads_pinned = @splat(false),
    });
    try std.testing.expectEqualStrings("/beta/First-1B-Q4_0.gguf", session.devices.model_paths[1]);
    try std.testing.expectEqualStrings("First-1B", session.engine.model);
    try std.testing.expect(std.mem.endsWith(u8, session.host_run.engine_model, "/First-1B-Q4_0.gguf"));
    try fixture.expectChosen("Other-2B");
    try std.testing.expect(session.model_sync_required);

    const beta = try RunTest.connectPhone(&peers[0]);
    defer net.close(beta);
    var painter: models.SyncPainter = .{};
    try models.apply(session, models.planSinks(session), session.selection.current().?, &painter);
    try std.testing.expectEqualStrings("/beta/Other-2B-Q4_0.gguf", session.devices.model_paths[1]);
    try std.testing.expectEqualStrings("Other-2B", session.engine.model);
    // A probe that names no model leaves the title on this one.
    session.adoptHelloModelName();
    try std.testing.expectEqualStrings("Other-2B", session.engine.model);
    try std.testing.expect(std.mem.endsWith(u8, session.host_run.engine_model, "/Other-2B-Q4_0.gguf"));
    try fixture.expectSpec(beta, "/beta/Other-2B-Q4_0.gguf", false);

    // Once more with nothing pending, and only strings that are still owned.
    replace(session, .{
        .primary = .{ .endpoint = "tcp:7779" },
        .peers = &.{},
        .targets = targets[0..1],
        .policies = @splat(.{}),
        .threads_pinned = @splat(false),
    });
    try std.testing.expectEqualStrings("", session.launch_options.engine_model);
    try std.testing.expectEqualStrings("Other-2B", session.engine.model);
    try fixture.expectChosen("Other-2B");
}
