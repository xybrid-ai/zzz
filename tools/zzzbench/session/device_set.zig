//! The devices on screen: how each is reached, what each is asked to run,
//! and the model each runs it on.
//!
//! Device 0 is the primary, the rest are the peers, and every list here is
//! in that order. A device is always named by its index.

const std = @import("std");
const proto = @import("proto");
const time_compat = @import("time_compat");

const connection = @import("connection.zig");
const host_lookup = @import("../host_lookup.zig");
const model_sync = @import("../model_sync.zig");
const run_policy = @import("../run_policy.zig");
const ssh_login = @import("../ssh_login.zig");
const ssh_transport = @import("../ssh_transport.zig");
const Peer = @import("../peer.zig").Peer;
const RunPolicy = run_policy.RunPolicy;

/// How long `settlePeers` waits for peers to finish connecting: enough for an
/// adb-forwarded probe to answer, and what an absent peer costs a script.
const settle_deadline_ms: usize = 3000;
const settle_step_ms: usize = 50;

/// How often `connectPeers` asks whether a host name has been found.
const lookup_step_ms: usize = 10;

/// One set at a time: `c` prepares another and puts it in this one's place.
///
/// It may be moved only until its primary is connected (see
/// `connection.Connection`), and only the event loop's thread may touch it.
pub const DeviceSet = struct {
    primary: connection.Connection,
    /// Owns every peer's connection. The array and the strings in it are in
    /// `arena`, or the launching command's when that is null.
    peers: []Peer,
    /// What discovery knows of each device, for handing it a model. May be
    /// shorter than the set: a device it does not reach is `unsupported`.
    /// Owned like `peers`.
    targets: []const model_sync.Target,
    /// The file each remote device opens for the chosen model, or "". Borrowed
    /// from the session's `selection`, and reset whenever that is replaced.
    model_paths: [model_sync.max_targets][]const u8 = @splat(""),
    /// What each device is asked to run; see `run_policy.zig`.
    policies: [model_sync.max_targets]RunPolicy,
    /// Whether the operator chose a device's thread count, with `--threads` or
    /// in the params grid. What the device reports never overwrites a choice.
    threads_pinned: [model_sync.max_targets]bool,
    /// Owns `peers`, `targets` and every string they and `primary` hold.
    /// Null for the devices the session was launched with.
    arena: ?std.heap.ArenaAllocator = null,

    pub fn deinit(self: *DeviceSet) void {
        for (self.peers) |*peer| peer.deinit();
        self.primary.deinit();
        // Last: the rest lives in it.
        if (self.arena) |*owned| owned.deinit();
        self.arena = null;
    }

    pub fn count(self: *const DeviceSet) usize {
        return self.peers.len + 1;
    }

    pub fn endpointFor(self: *const DeviceSet, index: usize) []const u8 {
        return if (index == 0) self.primary.endpoint else self.peers[index - 1].endpoint;
    }

    pub fn targetFor(self: *const DeviceSet, index: usize) model_sync.Target {
        return if (index < self.targets.len) self.targets[index] else .{ .kind = .unsupported };
    }

    /// Null while the device is not connected. Points into its connection.
    pub fn helloFor(self: *const DeviceSet, index: usize) ?*const proto.Hello {
        if (index == 0) {
            if (self.primary.sock_opt == null) return null;
            return self.primary.hello();
        }
        if (index - 1 >= self.peers.len) return null;
        const peer = &self.peers[index - 1];
        if (peer.sock_opt == null or !peer.have_hello) return null;
        return peer.helloPtr();
    }

    pub fn socketFor(self: *const DeviceSet, index: usize) ?std.posix.fd_t {
        if (index == 0) return self.primary.sock_opt;
        if (index - 1 >= self.peers.len) return null;
        return self.peers[index - 1].sock_opt;
    }

    /// What device `index` is asked to run.
    pub fn policyFor(self: *const DeviceSet, index: usize) RunPolicy {
        return self.policies[index];
    }

    /// What to call device `index` in the params grid: the name its
    /// probe reported, falling back to the peer's label and then its
    /// endpoint, so a column is never blank. Valid until the device's next
    /// Hello.
    pub fn labelFor(self: *const DeviceSet, index: usize) []const u8 {
        if (self.helloFor(index)) |hello| {
            const name = proto.Hello.nameSlice(&hello.device_name);
            if (name.len > 0) return name;
        }
        if (index == 0) return "primary";
        const peer = &self.peers[index - 1];
        return if (peer.label.len > 0) peer.label else peer.endpoint;
    }

    /// The first attempt at every peer, for when nothing else has to go on
    /// meanwhile. Their host names are looked up side by side and waited for
    /// together, for `host_lookup.patience_ms` at most: a peer that can be
    /// reached is connected when this returns, unless its name took longer.
    pub fn connectPeers(self: *DeviceSet, io: std.Io) void {
        self.connectPeersWithin(io, host_lookup.patience_ms);
    }

    fn connectPeersWithin(self: *DeviceSet, io: std.Io, lookup_wait_ms: u32) void {
        for (self.peers) |*peer| {
            if (peer.sock_opt == null) peer.tryReconnect();
        }
        // From here, when every lookup has begun: over SSH a peer that comes
        // before a name in the list can take longer than the limit to connect.
        const deadline_ns = time_compat.nanoTimestamp() + @as(i128, lookup_wait_ms) * std.time.ns_per_ms;
        while (time_compat.nanoTimestamp() < deadline_ns) {
            var looking = false;
            for (self.peers) |*peer| {
                if (!peer.link.lookup.isUnderWay()) continue;
                peer.tryReconnect();
                looking = looking or peer.link.lookup.isUnderWay();
            }
            if (!looking) return;
            std.Io.sleep(io, .fromMilliseconds(lookup_step_ms), .awake) catch return;
        }
    }

    /// Waits until every peer has connected, for `settle_deadline_ms` at most.
    /// `--model` plans its sinks from what each device says it can do, and
    /// refuses a peer that has not answered yet. A peer still dialling has no
    /// socket: `Peer.tryReconnect` keeps one only once a whole Hello is read.
    pub fn settlePeers(self: *DeviceSet, io: std.Io) void {
        var waited_ms: usize = 0;
        while (waited_ms < settle_deadline_ms) : (waited_ms += settle_step_ms) {
            var pending = false;
            for (self.peers) |*peer| {
                if (peer.sock_opt == null) {
                    peer.tryReconnect();
                    if (peer.sock_opt == null) pending = true;
                } else if (!peer.have_hello) {
                    _ = peer.pump(std.posix.POLL.IN);
                    if (!peer.have_hello) pending = true;
                }
            }
            if (!pending) return;
            std.Io.sleep(io, .fromMilliseconds(settle_step_ms), .awake) catch return;
        }
    }

    /// `adoptCoreCount` for every peer that has sent its Hello.
    pub fn adoptPeerCoreCounts(self: *DeviceSet) void {
        for (self.peers, 0..) |*peer, peer_index| {
            if (!peer.have_hello) continue;
            self.adoptCoreCount(peer_index + 1, peer.helloPtr());
        }
    }

    /// Take the device's performance-core count as its thread count, unless
    /// the operator chose one. Zero means the probe could not tell.
    pub fn adoptCoreCount(self: *DeviceSet, index: usize, hello: *const proto.Hello) void {
        if (index >= self.policies.len) return;
        if (self.threads_pinned[index]) return;
        if (hello.perf_cores == 0) return;
        self.policies[index].threads = hello.perf_cores;
    }

    /// Whether device `index` would receive a `RunSpec`, which is the
    /// only frame that carries the policy.
    pub fn remoteTakesPolicy(self: *const DeviceSet, index: usize) bool {
        const hello = self.helloFor(index) orelse return false;
        if (hello.has_engine != 1) return false;
        if (hello.proto_version < proto.run_spec_min_version) return false;
        return index < self.model_paths.len and self.model_paths[index].len > 0;
    }

    /// Whether any probe would start on `r`. When none would, the host-local
    /// runner may stand in for the primary.
    pub fn anyRemoteWillRun(self: *const DeviceSet) bool {
        for (0..@min(self.count(), self.policies.len)) |index| {
            const hello = self.helloFor(index) orelse continue;
            if (hello.has_engine != 1) continue;
            // A model this bench chose, or one the probe was launched with.
            if (index < self.model_paths.len and self.model_paths[index].len > 0) return true;
            if (proto.Hello.nameSlice(&hello.model_name).len > 0) return true;
        }
        return false;
    }

    /// The host-local runner is pumped into the primary's state, so it may
    /// only run for a device set that has this Mac there.
    pub fn hostIsPrimary(self: *const DeviceSet) bool {
        return self.targets.len > 0 and self.targets[0].kind == .host;
    }

    /// Whether this Mac is a peer. The local runner cannot run it there: there
    /// is only one, and its output goes into the primary's state.
    pub fn hasHostPeer(self: *const DeviceSet) bool {
        if (self.targets.len < 2) return false;
        for (self.targets[1..]) |target| {
            if (target.kind == .host) return true;
        }
        return false;
    }

    /// Whether a device selected again needs a new endpoint. A connected one
    /// keeps its own. An Android device that dropped off does not: replugging
    /// it removes its `adb forward`, and the old endpoint is a dead port. Its
    /// settings are kept either way.
    pub fn needsPreparing(self: *const DeviceSet, index: usize) bool {
        if (self.socketFor(index) != null) return false;
        const target = self.targetFor(index);
        // An SSH host that setup staged, found by discovery or typed as
        // `ssh:HOST`, has `ssh:HOST` as its target's id. It is staged again, in
        // case its directory is gone or damaged. A typed `ssh:HOST:DIR` names
        // its own directory and is only reconnected.
        return target.kind == .android or std.mem.startsWith(u8, target.id, ssh_transport.prefix);
    }

    /// The host of a device whose SSH login (`ssh_login`) has ended: its
    /// master left with a network drop or a reboot, and the device cannot
    /// reconnect until someone types the password again.
    pub fn endedLogin(self: *const DeviceSet) ?[]const u8 {
        for (0..self.count()) |index| {
            const ep = ssh_transport.parse(self.endpointFor(index)) catch continue;
            if (ssh_login.state(ep.host) == .gone) return ep.host;
        }
        return null;
    }

    /// Reconnect device `index` at once rather than at its next backoff.
    pub fn retryNow(self: *DeviceSet, index: usize) void {
        const link = if (index == 0) &self.primary.link else &self.peers[index - 1].link;
        link.retryNow();
    }
};

/// Whether some targets can be handed a model and some cannot. Giving it to
/// those that can would leave the rest measuring something else.
pub fn mixesModelSupport(targets: []const model_sync.Target) bool {
    var known: usize = 0;
    for (targets) |target| {
        if (target.kind != .unsupported) known += 1;
    }
    return known > 0 and known < targets.len;
}

/// A device with no target id is known by its endpoint, except an SSH
/// endpoint, which is known as `ssh:HOST` — the id discovery gives the
/// same machine — so the two stay one row. Borrows from `endpoint`.
pub fn deviceId(endpoint: []const u8) []const u8 {
    if (ssh_transport.isSsh(endpoint)) {
        if (ssh_transport.parse(endpoint)) |ep| return endpoint[0 .. ssh_transport.prefix.len + ep.host.len] else |_| {}
    }
    return endpoint;
}

const net = @import("net_compat");
const device = @import("../discovery/device.zig");
const device_comparison = @import("../device_comparison.zig");
const stand_in = @import("../stand_in.zig");
const RunTest = @import("test_support.zig").RunTest;
const Session = @import("session.zig").Session;

test "a device set that cannot share the selected model is recognised before it is installed" {
    const host: model_sync.Target = .{ .kind = .host, .id = "localhost" };
    const phone: model_sync.Target = .{ .kind = .android, .id = "pixel" };
    const iphone: model_sync.Target = .{ .kind = .unsupported };
    try std.testing.expect(!mixesModelSupport(&.{ host, phone }));
    try std.testing.expect(mixesModelSupport(&.{ host, phone, iphone }));
    // All-manual is not mixed: the host-local runner is the one sink.
    try std.testing.expect(!mixesModelSupport(&.{ iphone, iphone }));
}

test "a kept Android device that dropped off is prepared again, a connected one is not" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    var session = Session.init(.{ .multi = .race }, &peers, &RunTest.targets, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    // Replugged: the forward behind `tcp:8001` is gone.
    try std.testing.expect(session.devices.needsPreparing(1));
    // The Mac has no forward to lose, connected or not.
    try std.testing.expect(!session.devices.needsPreparing(0));
    const phone = try RunTest.connectPhone(&peers[0]);
    defer net.close(phone);
    try std.testing.expect(!session.devices.needsPreparing(1));
}

test "peers reached by a host name are connected once it is found, and none is waited for alone" {
    const Resolver = host_lookup.StandInResolver;
    var probe: stand_in.Probe = try .init();
    defer probe.deinit();
    const hello: proto.Hello = .{};
    probe.greeting = std.mem.asBytes(&hello);
    var endpoint_buf: [64]u8 = undefined;
    const by_name = try std.fmt.bufPrint(&endpoint_buf, "tcp:phone.local:{d}", .{try probe.listenOnTcp()});
    var peers = [_]Peer{
        .{ .label = "phone", .endpoint = by_name, .link = .{ .lookup = .{ .look_up = Resolver.lookUp } } },
        .{ .label = "absent", .endpoint = "/no-such-zzzbench-test-path/probe.sock" },
        .{ .label = "nowhere", .endpoint = "tcp:nowhere.local:1", .link = .{ .lookup = .{ .look_up = Resolver.lookUp } } },
    };
    var set: DeviceSet = .{
        .primary = .{ .endpoint = "/no-such-zzzbench-test-path/primary.sock" },
        .peers = &peers,
        .targets = &.{},
        .policies = @splat(.{}),
        .threads_pinned = @splat(false),
    };
    defer set.deinit();

    Resolver.hold(true);
    defer Resolver.release();
    const serving = try std.Thread.spawn(.{}, stand_in.Probe.serve, .{&probe});
    // Both names have to be asked for before either is answered.
    const answering = try std.Thread.spawn(.{}, Resolver.releaseOnceAsked, .{2});
    set.connectPeers(std.testing.io);
    const connected = peers[0].sock_opt != null and peers[0].have_hello;
    peers[0].deinit();
    answering.join();
    serving.join();
    try std.testing.expect(connected);
    try std.testing.expectEqual(null, probe.failure);
    try std.testing.expectEqual(2, Resolver.timesAsked());
    for (peers[1..]) |*peer| try std.testing.expectEqual(null, peer.sock_opt);
}

test "a slow peer does not use up the time of a host name after it" {
    const Resolver = host_lookup.StandInResolver;
    // It lets the bench connect, and never says Hello.
    var silent: stand_in.Probe = try .init();
    defer silent.deinit();
    var probe: stand_in.Probe = try .init();
    defer probe.deinit();
    const hello: proto.Hello = .{};
    probe.greeting = std.mem.asBytes(&hello);
    var endpoint_buf: [64]u8 = undefined;
    const by_name = try std.fmt.bufPrint(&endpoint_buf, "tcp:phone.local:{d}", .{try probe.listenOnTcp()});
    var peers = [_]Peer{
        .{ .label = "silent", .endpoint = silent.endpoint },
        .{ .label = "phone", .endpoint = by_name, .link = .{ .lookup = .{ .look_up = Resolver.lookUp } } },
    };
    var set: DeviceSet = .{
        .primary = .{ .endpoint = "/no-such-zzzbench-test-path/primary.sock" },
        .peers = &peers,
        .targets = &.{},
        .policies = @splat(.{}),
        .threads_pinned = @splat(false),
    };
    defer set.deinit();

    Resolver.hold(true);
    defer Resolver.release();
    const serving = try std.Thread.spawn(.{}, stand_in.Probe.serve, .{&probe});
    const answering = try std.Thread.spawn(.{}, Resolver.releaseOnceAsked, .{1});
    // Less than the silent peer is given for its Hello, about a second.
    set.connectPeersWithin(std.testing.io, 900);
    const connected = peers[1].sock_opt != null;
    peers[1].deinit();
    answering.join();
    serving.join();
    try std.testing.expect(connected);
    try std.testing.expectEqual(null, peers[0].sock_opt);
}

test "a device set that is closed gives up the lookups of its devices" {
    const Resolver = host_lookup.StandInResolver;
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:phone.local:1", .link = .{ .lookup = .{ .look_up = Resolver.lookUp } } }};
    var set: DeviceSet = .{
        .primary = .{ .endpoint = "tcp:tablet.local:1", .link = .{ .lookup = .{ .look_up = Resolver.lookUp } } },
        .peers = &peers,
        .targets = &.{},
        .policies = @splat(.{}),
        .threads_pinned = @splat(false),
    };
    {
        defer set.deinit();
        Resolver.hold(true);
        try std.testing.expect(!set.primary.tryReconnect());
        peers[0].tryReconnect();
        try std.testing.expectEqual(2, Resolver.slotsTaken());
    }
    Resolver.release();
    try std.testing.expectEqual(0, Resolver.slotsTaken());
}

test "an SSH device stays one row while it reconnects" {
    // No target id: the host, which is what discovery names the machine.
    try std.testing.expectEqualStrings(
        "ssh:bench@board.example",
        deviceId("ssh:bench@board.example:/home/bench/.cache/zzzbench/zzz-1a2b3c4d5e6f"),
    );
    try std.testing.expectEqualStrings("tcp:9200", deviceId("tcp:9200"));
    // A Linux row on screen matches the row a fresh scan produces.
    const current = [_]device.Candidate{
        .{ .platform = .linux, .id = "ssh:pi", .name = "Pi", .transport = "ssh", .endpoint = "ssh:pi:/srv/zzz" },
    };
    const discovered: device.Candidate = .{ .platform = .linux, .id = "ssh:pi", .name = "Raspberry Pi 5", .transport = "ssh" };
    try std.testing.expectEqual(@as(?usize, 0), device_comparison.find(&current, discovered));
}
