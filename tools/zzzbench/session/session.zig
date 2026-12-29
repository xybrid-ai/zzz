//! One dashboard, from the devices it opened to the keys it was sent.
//!
//! `Session` is the state everything here works on. It is made of parts that
//! keep to themselves — the devices (`device_set.zig`), the engine this Mac
//! runs (`host_run.zig`), the chosen model (`model_selection.zig`) — and of
//! the primary's figures, which the dashboard draws. What is done with it is
//! grouped beside it, each group using only the ones before it:
//!
//!   models.zig    choosing a model and getting it onto every device
//!   devices.zig   replacing the device set, renewing an SSH login
//!   runs.zig      starting, abandoning and completing a run
//!   events.zig    the loop: poll, fold in what arrived, redraw

const std = @import("std");
const proto = @import("proto");
const tui = @import("tuiz");

const cli = @import("../cli.zig");
const credit_mod = @import("../ui/credit.zig");
const dashboard = @import("../ui/dashboard.zig");
const device_set = @import("device_set.zig");
const engine_mod = @import("../engine.zig");
const logos = @import("../ui/logos.zig");
const model_selection = @import("../model_selection.zig");
const model_sync = @import("../model_sync.zig");
const run_policy = @import("../run_policy.zig");
const HostRun = @import("host_run.zig").HostRun;
const Output = @import("../output.zig").Output;
const Peer = @import("../peer.zig").Peer;
const Series = @import("../series.zig").Series;
const UiState = @import("../ui/state.zig").UiState;

comptime {
    // `DeviceSet` has a place in every list for the primary and each peer.
    std.debug.assert(model_sync.max_targets == cli.max_peers + 1);
}

/// Live state for one bench session: the devices, the sample histories, the
/// engine, and everything the UI reads.
///
/// It must not move after `connect`: `engine.model` and the slices of a Hello
/// point into it. Only the event loop's thread may touch it. The threads the
/// bench does start — an SSH session's supervisor, the device picker's checks
/// — are never given a pointer into it.
pub const Session = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    /// These, and every string in `launch_options`, are the caller's of
    /// `init` and outlive the session, but for `launch_options.endpoint`,
    /// which is as old as `devices`.
    workspace_path: []const u8,
    cache_root: []const u8,
    home: ?[]const u8,
    config_home: ?[]const u8,
    environ: *const std.process.Environ.Map,
    launch_options: cli.Dashboard,

    devices: device_set.DeviceSet,
    host_run: HostRun,

    /// Owns the chosen model and its paths on the devices. `models.adopt`
    /// points the fields that borrow from it at a new one; `devices.replace`
    /// moves it to the session it builds; `deinit` frees it.
    selection: model_selection.Selection = .{},
    /// The chosen model has not reached every device: nothing may run until
    /// it is sent again.
    model_sync_required: bool = false,
    /// Title-bar model name to use when the probe's Hello carries
    /// none. Held separately rather than assigned once, because
    /// `engine.model` is overwritten with a slice into the primary's Hello on
    /// every Hello — on a reconnect whose Hello has no name, the old
    /// slice would point into a refilled buffer and render garbage.
    fallback_model_name: []const u8,
    /// `--model`: a choice made on the command line instead of through
    /// the picker, applied once the alternate screen is up.
    pending_model: []const u8,

    // The primary's figures. Those of a run (`engine`, `output` and
    // `race_tok_series`) come from its probe or from `host_run`, never from
    // both at once: `runs.start` sees to that. The rest comes from its probe,
    // also while the host engine runs.

    /// `engine.model` borrows from the primary's Hello, from
    /// `fallback_model_name`, or from what that borrows from.
    engine: engine_mod.Engine,
    compare: ?engine_mod.Engine,
    /// Text the primary generated this run.
    output: Output = .{},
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
    ui: UiState = .{},
    /// When to say again that an SSH login has ended (`devices.remindLogin`).
    login_reminder_at_ns: i128 = 0,

    /// A session on devices nobody has connected to yet. It takes over the
    /// peers' connections and borrows the rest: see the fields.
    pub fn init(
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
            .workspace_path = workspace_path,
            .cache_root = cache_root,
            .home = environ.get("HOME"),
            .config_home = environ.get("XDG_CONFIG_HOME"),
            .environ = environ,
            .launch_options = opts,
            .devices = .{
                .primary = .{ .endpoint = opts.endpoint orelse cli.default_endpoint },
                .peers = peers,
                .targets = model_targets,
                .policies = @splat(opts.workload.policy()),
                .threads_pinned = @splat(opts.workload.threads != null),
            },
            .host_run = .{
                .engine_bin = opts.engine_bin,
                .engine_model = opts.engine_model,
                .runner = .{ .allocator = allocator, .io = io },
            },
            .fallback_model_name = fallback,
            .pending_model = opts.model,
            .engine = engine,
            .compare = opts.compare,
            .logo = if (opts.logo.len > 0) logos.byName(opts.logo) else null,
            .logo_at = opts.logo_at,
            .credit_line = opts.credit,
            .multi = opts.multi,
            .prompt = opts.workload.prompt,
            .ui = .{ .show_output = opts.show_output },
        };
    }

    pub fn deinit(self: *Session) void {
        self.host_run.deinit();
        self.devices.deinit();
        // After the devices and the run, whose paths point into it.
        self.selection.deinit();
    }

    /// What this session was launched to look for; everything, if it was
    /// launched on typed endpoints alone.
    pub fn launchDiscovery(self: *const Session) cli.Discovery {
        return self.launch_options.discovery orelse .{};
    }

    pub fn connect(self: *Session) !void {
        try self.devices.primary.connect();
        self.adoptHelloModelName();
    }

    /// Mark the probe as disconnected and put the next attempt to reconnect
    /// off. Also for one that never connected: that is a failure too, and the
    /// wait grows with each (`Link.drop`).
    pub fn scheduleReconnect(self: *Session) void {
        self.devices.primary.drop();
        if (!self.host_run.isRunning() and self.engine.progress.isRunning()) self.engine.progress.markFailed();
        self.engine.progress.connectionLost();
        self.ui.setStatus("probe disconnected — reconnecting...");
    }

    /// Retry the primary connection if the backoff window has elapsed.
    /// Returns true when something render-visible changed.
    pub fn tryReconnect(self: *Session) bool {
        if (!self.devices.primary.tryReconnect()) return false;
        self.ui.clearStatus();
        self.ui.flash("probe reconnected");
        self.hardware_info = .{};
        self.have_hardware_info = false;
        self.adoptHelloModelName();
        return true;
    }

    /// Hello's model name wins over the local-engine fallback — the
    /// probe knows what file it is actually going to spawn. The slice
    /// points into the connection, so this has to follow every Hello taken.
    pub fn adoptHelloModelName(self: *Session) void {
        const hello = self.devices.primary.hello();
        const name = proto.Hello.nameSlice(&hello.model_name);
        self.engine.model = if (name.len > 0) name else self.fallback_model_name;
        self.devices.adoptCoreCount(0, hello);
    }

    pub fn progressFor(self: *Session, index: usize) *engine_mod.Progress {
        return if (index == 0) &self.engine.progress else &self.devices.peers[index - 1].engine_progress;
    }

    pub fn isAnyRunning(self: *Session) bool {
        if (self.host_run.isRunning() or self.engine.progress.isRunning()) return true;
        for (self.devices.peers) |*peer| if (peer.engine_progress.isRunning()) return true;
        return false;
    }

    /// A selected model remains runnable after the engine unloads its
    /// weights. Use the launch configuration, not resident memory or
    /// the last run's display name, for both the hint and the run action.
    pub fn hasRunModel(self: *const Session) bool {
        if (self.model_sync_required) return false;
        const devices = &self.devices;
        if (self.multi == .race) {
            for (0..devices.count()) |index| {
                const local_fallback = index == 0 and devices.targetFor(index).kind == .unsupported and !devices.anyRemoteWillRun();
                if (devices.targetFor(index).kind == .host or local_fallback) {
                    if (!self.host_run.isReady()) return false;
                    continue;
                }
                const hello = devices.helloFor(index) orelse return false;
                if (hello.has_engine != 1) return false;
                if (devices.model_paths[index].len == 0 and proto.Hello.nameSlice(&hello.model_name).len == 0) return false;
            }
            return true;
        }
        return devices.anyRemoteWillRun() or self.host_run.isReady();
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
    /// This mirrors `runs.start` exactly, and has to: the question it
    /// answers is "will the next `r` use this device's policy", and any
    /// disagreement between the two shows up as a figure on screen that
    /// nothing sent.
    pub fn policyManaged(self: *const Session, index: usize) bool {
        if (self.devices.remoteTakesPolicy(index)) return true;
        // Everything below is the host-local runner, which reads policy
        // 0 and writes into the primary's state. There is exactly one
        // of it, so a host target sitting at a peer index does not get
        // its own run — `runs.start` skips it — and must not advertise a
        // policy it will never use.
        if (index != 0 or !self.host_run.isReady()) return false;
        return self.devices.hostIsPrimary() or !self.devices.anyRemoteWillRun();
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
        const count = @min(self.devices.count(), self.devices.policies.len);
        for (0..count) |index| {
            buf[index] = if (self.policyManaged(index)) .{
                .policy = self.devices.policies[index],
                // A `--prompt` makes the engine prefill the prompt's
                // own encoded length, so our prefill count is not what
                // ran and does not get printed.
                .prompt_overrides_prefill = self.prompt.len > 0,
            } else null;
        }
        return buf[0..count];
    }

    /// Draw the session as it is. Everything the dashboard reads is handed to
    /// it here, for this one call.
    pub fn render(self: *Session, view: tui.Viewport) !void {
        var policy_buf: [model_sync.max_targets]?run_policy.Shown = undefined;
        try dashboard.render(.{
            .frame = &self.current,
            .tok_lane = if (self.multi == .race) &self.race_tok_series else &self.tok_lane,
            .prime_lane = &self.prime_lane,
            .engine = self.engine,
            .compare = self.compare,
            .hello = self.devices.primary.hello(),
            .hardware_info = if (self.have_hardware_info) &self.hardware_info else null,
            .peers = self.devices.peers,
            .credit = self.credit(),
            .credit_at = self.logo_at,
            .multi = self.multi,
            .needs_model = !self.hasRunModel(),
            .local_run_live = self.host_run.isRunning(),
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

test "a session drawn before its primary connects has an empty Hello, not stale bytes" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{ .endpoint = "tcp:8000" }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    const hello = session.devices.primary.hello();
    try std.testing.expectEqualStrings("", proto.Hello.nameSlice(&hello.device_name));
    try std.testing.expectEqualStrings("", proto.Hello.nameSlice(&hello.model_name));
    try std.testing.expectEqualStrings("", proto.Hello.sourceSlice(&hello.source));
    try std.testing.expectEqual(@as(u8, 0), hello.has_engine);
}

test "a typed thread count holds a device to it, and the default gives way" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    const hello: proto.Hello = .{ .perf_cores = 8 };
    for ([_]struct { typed: ?u32, threads: u32 }{ .{ .typed = 6, .threads = 6 }, .{ .typed = null, .threads = 8 } }) |case| {
        var session = Session.init(.{ .workload = .{ .threads = case.typed } }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
        session.devices.adoptCoreCount(0, &hello);
        try std.testing.expectEqual(case.threads, session.devices.policies[0].threads);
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
