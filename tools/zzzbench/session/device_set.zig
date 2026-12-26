//! The devices on screen: how each is reached, what each is asked to run,
//! and the model each runs it on.
//!
//! Device 0 is the primary, the rest are the peers, and every list here is
//! in that order. A device is always named by its index.

const std = @import("std");
const proto = @import("proto");

const connection = @import("connection.zig");
const model_sync = @import("../model_sync.zig");
const run_policy = @import("../run_policy.zig");
const ssh_login = @import("../ssh_login.zig");
const ssh_transport = @import("../ssh_transport.zig");
const wire = @import("../wire.zig");
const Peer = @import("../peer.zig").Peer;
const RunPolicy = run_policy.RunPolicy;

/// How long `settlePeers` waits for peers to finish connecting. Long enough
/// for an adb-forwarded probe to answer, short enough that a genuinely
/// absent peer does not stall a scripted capture.
const settle_deadline_ms: usize = 3000;
const settle_step_ms: usize = 50;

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
    /// What each device is asked to run. One per device on purpose — see
    /// `run_policy.zig`.
    policies: [model_sync.max_targets]RunPolicy,
    /// Whether a device's thread count was chosen by the operator
    /// (`--threads`, or the params grid) rather than left at the
    /// default. A chosen value is never overwritten by what the device
    /// reports about itself.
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

    /// The policy for one socket. Indexes past the array fall back to
    /// the primary's, which is also what a manual session with no
    /// discovery metadata gets.
    pub fn policyFor(self: *const DeviceSet, index: usize) RunPolicy {
        return self.policies[@min(index, self.policies.len - 1)];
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

    /// Give peers a moment to finish connecting.
    ///
    /// `--model` plans its sinks from what each device says it can do,
    /// and a peer that has not answered yet is refused — which would
    /// turn a scripted capture into a silent no-op.
    ///
    /// The not-ready state is `sock_opt == null`, not "connected but
    /// silent": `Peer.tryReconnect` publishes the socket only *after*
    /// the whole Hello has been read, so a peer still dialling has no
    /// socket at all. Waiting on the other condition returned immediately
    /// and made this whole function a no-op.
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

    /// Fold every connected peer's reported core count into its
    /// policy. Cheap enough to run on any dirty frame: at most four
    /// peers, each a couple of comparisons.
    pub fn adoptPeerCoreCounts(self: *DeviceSet) void {
        for (self.peers, 0..) |*peer, peer_index| {
            if (!peer.have_hello) continue;
            self.adoptCoreCount(peer_index + 1, peer.helloPtr());
        }
    }

    /// Take the device's own performance-core count as this device's
    /// thread default. Only while the operator has not chosen one, and
    /// only when the probe reports it. Zero means unknown, including
    /// on the synthetic macOS path.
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

    /// Whether any probe would start on `r`. This is what decides
    /// whether the local runner is the engine path at all — it only
    /// runs as the fallback when nothing remote can.
    pub fn anyRemoteWillRun(self: *const DeviceSet) bool {
        for (0..@min(self.count(), self.policies.len)) |index| {
            const hello = self.helloFor(index) orelse continue;
            if (hello.has_engine != 1) continue;
            // Either a model this bench selected, or one the probe was
            // launched with — both make it runnable.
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

    /// A host target sitting behind the primary. There is only ever one
    /// local runner, and its output lands in the primary's state, so a
    /// host peer is a target the dashboard has to decline rather than
    /// quietly mix in.
    pub fn hasHostPeer(self: *const DeviceSet) bool {
        if (self.targets.len < 2) return false;
        for (self.targets[1..]) |target| {
            if (target.kind == .host) return true;
        }
        return false;
    }

    /// A device already in the comparison keeps its endpoint — unless it
    /// is an Android one that has dropped off. After a replug its `adb
    /// forward` is gone, discovery folds the phone back into this same
    /// row, and the old endpoint is a dead port: reselecting the phone
    /// then retried it for the rest of the session, with no gesture left
    /// that could repair it. Its settings are kept either way.
    pub fn needsPreparing(self: *const DeviceSet, index: usize) bool {
        if (self.socketFor(index) != null) return false;
        const target = self.targetFor(index);
        // So does an SSH host that setup staged, found by discovery or
        // typed as `ssh:HOST` (its target names it `ssh:HOST`): a staged
        // directory removed or damaged since would otherwise be
        // reconnected to forever. A typed `ssh:HOST:DIR` names its own
        // directory and is only reconnected.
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

/// Some targets can be handed a model and some cannot. Pushing to
/// the subset that can would leave the rest benching something
/// else, which is worse than refusing.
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
