//! One run across the devices of a session: `r` starts it on every device
//! that can take it, and each device reports its own part until all are done.
//!
//! The bench can stop only the engine it started itself. What a probe has
//! started runs its course on the device, so a run it will not finish is
//! written off here (`abandon`), not ended.

const std = @import("std");
const proto = @import("proto");
const time_compat = @import("time_compat");

const engine_mod = @import("../engine.zig");
const model_sync = @import("../model_sync.zig");
const models = @import("models.zig");
const params_editor = @import("../params_editor.zig");
const ssh_transport = @import("../ssh_transport.zig");
const wire = @import("../wire.zig");
const RunPolicy = @import("../run_policy.zig").RunPolicy;
const Session = @import("session.zig").Session;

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

fn startRemote(session: *Session, index: usize, want_text: bool) RemoteStart {
    if (session.progressFor(index).abandoned) return .finishing_abandoned;
    const fd = session.devices.socketFor(index) orelse return .unavailable;
    const hello = session.devices.helloFor(index) orelse return .unavailable;
    if (hello.has_engine != 1) return .unavailable;
    // Re-read the capability from the Hello in hand rather than
    // trusting that a path was cached earlier: this socket may
    // have reconnected to a probe without RunSpec support,
    // which reads the RunSpec magic as a desync and hangs up —
    // while the dashboard counts the run as started.
    const speaks_run_spec = hello.proto_version >= proto.run_spec_min_version;
    if (speaks_run_spec and session.devices.model_paths[index].len > 0) {
        const policy = session.devices.policyFor(index);
        // A version-1 probe reads the kernel byte as reserved and
        // runs `auto` anyway, while the dashboard would label the
        // result with the kernel that was asked for. Refuse the
        // run rather than publish a mislabelled A/B.
        if (policy.kernel != .auto and hello.proto_version < proto.kernel_pin_min_version) {
            return .needs_newer_probe;
        }
        wire.sendRunSpec(fd, .{
            .model = session.devices.model_paths[index],
            .prompt = session.prompt,
            .threads = policy.threads,
            .n_prompt = policy.n_prompt,
            .n_generate = policy.n_generate,
            .kernel = @intFromEnum(policy.kernel),
            .run_now = true,
            .want_text = want_text,
        }) catch return .unavailable;
        session.progressFor(index).markStarted(policy.n_generate);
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
    if (session.devices.policyFor(index).kernel != .auto) return .needs_model_for_pin;
    wire.sendRunRequest(fd, want_text) catch return .unavailable;
    session.progressFor(index).markStarted(0);
    return .started;
}

pub const abandon_prompt = "comparison still running — press r again to abandon it";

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
pub fn abandon(session: *Session) void {
    const local_was_running = session.host_run.isRunning();
    session.host_run.stop();
    var abandoned: usize = 0;
    for (0..session.devices.count()) |index| {
        const progress = session.progressFor(index);
        if (!progress.isRunning()) continue;
        // The local engine is dead once `stop` returns; nothing of
        // its run can arrive late, so there is nothing to hold off.
        if (index == 0 and local_was_running) progress.markFailed() else progress.markAbandoned();
        abandoned += 1;
    }
    session.ui.last_done_ns = time_compat.nanoTimestamp();
    session.ui.flashFmt("comparison abandoned · {d} device{s} marked failed", .{
        abandoned,
        if (abandoned == 1) @as([]const u8, "") else "s",
    });
}

/// Broadcast a RunRequest to every connected probe that can spawn
/// an engine, falling back to the host-local binary when none can.
pub fn start(session: *Session) void {
    startWithPicker(session, models.choose);
}

// Keep terminal input at the boundary so the complete selection-to-run
// transition can also be exercised without an interactive terminal.
pub fn startWithPicker(session: *Session, comptime pick: fn (*Session) bool) void {
    if (session.multi == .race and session.isAnyRunning()) {
        // A comparison is not restarted under the devices still in
        // it. But refusal alone left no way out when one of them
        // never reports, so a second press while the explanation is
        // still on screen is taken as the operator overruling it.
        if (session.ui.isFlashing(abandon_prompt)) abandon(session) else session.ui.flash(abandon_prompt);
        return;
    }
    if (!session.hasRunModel()) {
        const plan = models.planSinks(session);
        if (plan.refusal == null) {
            const chosen = if (session.model_sync_required) session.selection.current() else null;
            if (chosen) |model| {
                // A device that reconnects after selection still needs
                // the chosen model; retry that sync before starting.
                var painter: models.SyncPainter = .{};
                models.apply(session, plan, model, &painter) catch return;
            } else if (!pick(session)) return;
        } else {
            session.ui.flash(plan.refusal.?);
            return;
        }
    }
    reset(session);

    // Ask for text when the panel is open, or when this bench has a
    // prompt for the engine it might spawn itself. Not always:
    // without a prompt somewhere the engine decodes a random token
    // sequence, and streaming that back is bandwidth spent on noise.
    //
    // The panel being open is the load-bearing half for a device.
    // A probe carries its own `--prompt` — what a phone is asked to
    // generate belongs to the phone's config — so the bench's copy
    // says nothing about whether that probe will produce text.
    const want_text = session.ui.show_output or session.prompt.len > 0;
    var sent_remote: usize = 0;
    var awaiting_model: usize = 0;
    var stale_probe: usize = 0;
    var unpinnable: usize = 0;
    var finishing: usize = 0;
    for (session.devices.targets, 0..) |target, index| {
        if (target.kind != .android and target.kind != .ssh) continue;
        switch (startRemote(session, index, want_text)) {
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
    if (session.devices.targets.len == 0 or session.devices.targets[0].kind == .unsupported) {
        switch (startRemote(session, 0, want_text)) {
            .started => sent_remote += 1,
            .needs_model => awaiting_model += 1,
            .needs_newer_probe => stale_probe += 1,
            .needs_model_for_pin => unpinnable += 1,
            .finishing_abandoned => finishing += 1,
            .unavailable => {},
        }
    }
    for (session.devices.peers, 0..) |_, peer_index| {
        const target_index = peer_index + 1;
        if (target_index < session.devices.targets.len and session.devices.targets[target_index].kind != .unsupported) continue;
        switch (startRemote(session, target_index, want_text)) {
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
    const host_is_primary = session.devices.hostIsPrimary();
    const host_is_peer = session.devices.hasHostPeer();
    // Nor as the fallback while a probe is still finishing an
    // abandoned run: with nothing else started that is the primary,
    // and its reports share the state the runner would write. Nor ever
    // for an SSH primary: that row is another machine, and this Mac's
    // numbers would be shown as its.
    const primary_is_remote = ssh_transport.isSsh(session.devices.primary.endpoint);
    const run_local = host_is_primary or (!primary_is_remote and sent_remote == 0 and finishing == 0);
    var sent_local: usize = 0;
    if (run_local and session.host_run.isReady()) {
        // The local runner is the primary's engine, so it takes
        // the primary's policy.
        const policy = session.devices.policyFor(0);
        session.host_run.start(policy, session.prompt) catch |e| {
            if (e == error.EngineTierMismatch) {
                session.ui.flash("engine start failed: this Mac's engine is built for another CPU tier; restart zzzbench for the fix");
            } else {
                session.ui.flashFmt("engine start failed: {s}", .{@errorName(e)});
            }
            session.engine.progress.markFailed();
            return;
        };
        session.progressFor(0).markStarted(policy.n_generate);
        sent_local = 1;
    }
    const started = sent_remote + sent_local;
    if (started > 0) {
        if (finishing > 0) {
            session.ui.flashFmt("engine running ({d} device{s}) · {d} still finishing an abandoned run", .{
                started,
                if (started == 1) @as([]const u8, "") else @as([]const u8, "s"),
                finishing,
            });
        } else if (host_is_peer and sent_local == 0) {
            session.ui.flashFmt("engine running ({d} device{s}) · this Mac needs its own probe engine", .{
                started,
                if (started == 1) @as([]const u8, "") else @as([]const u8, "s"),
            });
        } else {
            session.ui.flashFmt("engine running ({d} device{s})", .{
                started,
                if (started == 1) @as([]const u8, "") else @as([]const u8, "s"),
            });
        }
        return;
    }

    if (finishing > 0) {
        session.ui.flashFmt("{d} device{s} still finishing an abandoned run — wait, or remove with c", .{
            finishing,
            if (finishing == 1) @as([]const u8, "") else "s",
        });
        return;
    }
    if (unpinnable > 0) {
        session.ui.flashFmt("{d} probe{s} run their own startup config — press m to pin a kernel, or set it to auto", .{
            unpinnable,
            if (unpinnable == 1) @as([]const u8, "") else "s",
        });
        return;
    }
    if (stale_probe > 0) {
        session.ui.flashFmt("{d} probe{s} cannot pin a kernel — relaunch them, or set q4_0 kernel to auto", .{
            stale_probe,
            if (stale_probe == 1) @as([]const u8, "") else "s",
        });
        return;
    }
    if (awaiting_model > 0) {
        session.ui.flashFmt("press m to choose a model ({d} device{s} waiting)", .{
            awaiting_model,
            if (awaiting_model == 1) @as([]const u8, "") else @as([]const u8, "s"),
        });
        return;
    }
    // Host-local fallback: only when no remote probe could spawn.
    // Kept for the dev loop where bench, synthetic probe, and
    // engine all live on the same machine.
    if (session.host_run.engine_bin.len == 0) {
        session.ui.flash(engine_mod.setup_hint);
        return;
    }
    session.ui.flash("no model selected — press m");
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
pub fn reset(session: *Session) void {
    if (!session.engine.progress.isRunning()) {
        session.engine.tok_s = 0;
        session.engine.progress.reset();
        session.race_tok_series = .{};
        session.output.reset();
    }
    for (session.devices.peers) |*p| {
        if (!p.engine_progress.isRunning()) p.resetRun();
    }
}

/// Open the run-params grid. Nothing is pushed and no probe is
/// restarted — the numbers ride the next `r` in its `RunSpec`.
pub fn editPolicies(session: *Session) void {
    if (session.isAnyRunning()) {
        session.ui.flash("finish the current benchmark before changing params");
        return;
    }
    const count = @min(session.devices.count(), session.devices.policies.len);
    var label_buf: [model_sync.max_targets][]const u8 = undefined;
    for (0..count) |index| label_buf[index] = session.devices.labelFor(index);

    var managed_buf: [model_sync.max_targets]bool = undefined;
    for (0..count) |index| managed_buf[index] = session.policyManaged(index);

    var edited: [model_sync.max_targets]RunPolicy = session.devices.policies;
    const applied = params_editor.interactive(
        label_buf[0..count],
        edited[0..count],
        managed_buf[0..count],
    ) catch |err| {
        session.ui.flashFmt("params editor failed: {s}", .{@errorName(err)});
        return;
    };
    if (!applied) {
        session.ui.flash("params unchanged");
        return;
    }
    // Pin only the thread counts the operator actually moved.
    // Pinning all of them would mean that opening `p` to nudge a
    // token count freezes every device at whatever placeholder was
    // on screen — including a peer still connecting, whose real
    // core count would then never be adopted and which would run
    // the next `r` at the default 4.
    for (session.devices.policies[0..count], edited[0..count], 0..) |before, after, index| {
        if (before.threads != after.threads) session.devices.threads_pinned[index] = true;
    }
    var changed = false;
    for (session.devices.policies[0..count], edited[0..count]) |before, after| {
        if (!before.eql(after)) changed = true;
    }
    session.devices.policies = edited;
    if (changed) {
        // The numbers on screen were produced by the old settings.
        // Leaving them beside the new ones would attribute a
        // finished run to a policy it never ran under — which is
        // the whole failure the policy display exists to prevent.
        reset(session);
    }
    session.ui.flash("run params updated — press r");
}

/// Fold a report into the primary's figures, whether its probe sent it or this
/// Mac's own engine did.
pub fn applyReport(session: *Session, rep: proto.EngineReport) void {
    // Not the run on screen if the operator abandoned the one this
    // device is still finishing — see `Progress.take`.
    if (!session.engine.progress.take(rep)) return;
    const rate = session.engine.progress.decode_tok_s;
    if (session.multi == .race and engine_mod.validTokS(rate)) session.race_tok_series.push(rate);
    if (engine_mod.validTokS(rate) or rep.phase == engine_mod.phase_done) {
        session.engine.tok_s = rate;
    }
    if (rep.phase == engine_mod.phase_done) noteFinished(session, rate);
}

/// The host-local engine went away without a final report — it
/// crashed, failed to load a model, or the user pressed `r` to
/// stop it. Whatever the cause, the run produced no result.
///
/// Stopping the engine leaves `engine.progress` at its last mid-run
/// values. Left there, the title bar would read `decoding` forever,
/// and — since the decode lane samples the run's rate on every
/// telemetry tick — the chart would go on extending a flat line at the
/// final rate with no engine behind it. Failed rather than done: a killed
/// run's last partial running average is not the finished figure.
pub fn noteHostStopped(session: *Session) void {
    if (!session.engine.progress.isRunning()) return;
    session.engine.progress.markFailed();
    session.ui.last_done_ns = time_compat.nanoTimestamp();
}

fn noteFinished(session: *Session, tok_s: f32) void {
    session.ui.last_done_ns = time_compat.nanoTimestamp();
    if (session.multi == .race) {
        noteComparisonProgress(session);
        return;
    }
    // Neither lane is touched: the run's columns stay on screen
    // and scroll off the left over the following seconds while
    // load keeps ticking below them. Clearing a lane here — or
    // swapping the panel to a different series — is what made the
    // chart jump at the end of every run.
    if (session.engine.progress.state() == .complete) {
        session.ui.flashFmt("engine done — {d:.2} tok/s", .{tok_s});
    } else {
        session.ui.flash("engine finished without a result");
    }
}

/// Counted against the devices that took the run, not the devices
/// on screen. `r` skips a device whose probe is stale, has no
/// engine, or is not connected yet, and that device stays
/// `never_ran`; measured against every column, a comparison with
/// one such device read `waiting for remaining devices` for good.
pub fn noteComparisonProgress(session: *Session) void {
    var started: usize = 0;
    var finished: usize = 0;
    var failed: usize = 0;
    for (0..session.devices.count()) |index| {
        switch (session.progressFor(index).state()) {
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
    const idle = session.devices.count() - started;
    if (failed > 0) {
        session.ui.flashFmt("{d}/{d} finished · {d} failed", .{ finished, started, failed });
    } else if (finished < started) {
        session.ui.flashFmt("{d}/{d} finished · waiting for remaining devices", .{ finished, started });
    } else if (idle > 0) {
        session.ui.flashFmt("comparison complete · {d} of {d} devices ran", .{ started, started + idle });
    } else {
        session.ui.flashFmt("comparison complete · {d} devices", .{started});
    }
}

const failing_io = @import("../failing_io.zig");
const net = @import("net_compat");
const test_support = @import("test_support.zig");
const Peer = @import("../peer.zig").Peer;
const RunTest = test_support.RunTest;
const SelectTest = test_support.SelectTest;

test "run selection starts the local process immediately after the model is applied" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var engine_fixture = try RunTest.engineFixture();
    defer engine_fixture.deinit();
    var session = Session.init(.{ .engine_bin = engine_fixture.path, .workload = .{ .n_generate = 64 } }, &.{}, RunTest.targets[0..1], std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    try std.testing.expect(!session.hasRunModel());
    startWithPicker(&session, RunTest.choose);
    try std.testing.expectEqualStrings(RunTest.model.path, session.host_run.engine_model);
    try std.testing.expect(session.host_run.isRunning());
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
    startWithPicker(&session, RunTest.cancel);
    try std.testing.expect(!session.host_run.isRunning());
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
    session.devices.model_paths[1] = "/data/local/tmp/selected.gguf";
    session.devices.policies[1] = .{ .threads = 2, .n_prompt = 16, .n_generate = 64 };
    start(&session);
    try std.testing.expect(session.host_run.isRunning());
    try std.testing.expect(session.engine.progress.isRunning());
    try std.testing.expect(peers[0].engine_progress.isRunning());
    try std.testing.expectEqual(@as(u32, 64), peers[0].engine_progress.tokens_total);
    try std.testing.expectEqualStrings("engine running (2 devices)", session.ui.currentFlash().?);
    var frame_buf: [proto.max_frame_bytes]u8 align(8) = undefined;
    const expected = try proto.RunSpec.encode(&frame_buf, .{
        .model = session.devices.model_paths[1],
        .prompt = "shared prompt",
        .threads = 2,
        .n_prompt = 16,
        .n_generate = 64,
        .run_now = true,
        .want_text = true,
    });
    try RunTest.expectFrame(phone, expected);
    start(&session);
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
    start(&session);
    try std.testing.expect(!session.host_run.isRunning());
    try std.testing.expect(!session.isAnyRunning());
    try std.testing.expect(session.model_sync_required);
    try std.testing.expectEqualStrings(requested.path, session.selection.current().?.path);
    try std.testing.expectEqual(@as(f32, 42), session.engine.tok_s);
    try std.testing.expectEqual(@as(usize, 1), session.tok_lane.count);
    try std.testing.expectEqualStrings("model sync failed: FileNotFound", session.ui.currentFlash().?);
    try RunTest.expectNoRequest(phone);
}

test "Mac-only run with missing setup keeps its result and gives one recovery action" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    const targets = [_]model_sync.Target{.{ .kind = .host, .id = "localhost" }};
    var session = Session.init(.{}, &.{}, &targets, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    session.engine.tok_s = 42;
    start(&session);
    try std.testing.expectEqualStrings(engine_mod.setup_hint, session.ui.currentFlash().?);
    try std.testing.expectEqual(@as(f32, 42), session.engine.tok_s);
    try std.testing.expect(!session.host_run.isRunning());
}

test "a second r abandons a comparison whose device never reports" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    var session = Session.init(.{ .endpoint = "tcp:8000", .multi = .race }, &peers, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    // The probe took the run and went silent: no report will ever clear it.
    session.progressFor(1).markStarted(64);
    start(&session);
    try std.testing.expect(session.isAnyRunning());
    // An unrelated flash in between disarms the prompt rather than
    // letting a stray keypress land on a confirmation nobody can see.
    session.ui.flash("output shown");
    start(&session);
    try std.testing.expect(session.isAnyRunning());
    try std.testing.expectEqualStrings(abandon_prompt, session.ui.currentFlash().?);
    start(&session);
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
    session.devices.model_paths[1] = "/data/local/tmp/selected.gguf";
    session.devices.policies[1] = .{ .threads = 2, .n_prompt = 16, .n_generate = 64 };
    start(&session);
    var spec_buf: [proto.max_frame_bytes]u8 align(8) = undefined;
    const first = try proto.RunSpec.encode(&spec_buf, .{ .model = session.devices.model_paths[1], .prompt = "", .threads = 2, .n_prompt = 16, .n_generate = 64, .run_now = true, .want_text = false });
    try RunTest.expectFrame(phone, first);

    // The phone is slow, not dead. The operator gives up on it anyway.
    start(&session);
    start(&session);
    try std.testing.expect(!session.isAnyRunning());
    // The Mac's engine is gone for good; only the phone can report late.
    try std.testing.expect(!session.engine.progress.abandoned);
    try std.testing.expect(peers[0].engine_progress.abandoned);

    // New params, then the old run — still at t2 — finally reports.
    session.devices.policies[1].threads = 8;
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
    start(&session);
    try RunTest.expectNoRequest(phone);
    try std.testing.expect(session.host_run.isRunning());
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

test "a comparison does not wait on a device that never took the run" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    var session = Session.init(.{ .endpoint = "tcp:8000", .multi = .race }, &peers, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    // `r` reached the Mac only; the phone's probe was not up to take it.
    session.progressFor(0).markStarted(64);
    var report = std.mem.zeroes(proto.EngineReport);
    report.phase = engine_mod.phase_done;
    report.token_index = 64;
    report.tokens_total = 64;
    report.decode_tok_s = 300;
    applyReport(&session, report);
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
    applyReport(&session, report);
    try std.testing.expectEqual(@as(usize, 0), session.race_tok_series.count);
    try std.testing.expectEqual(@as(f32, 40), session.engine.tok_s);
}

test "r retries the model its second device did not get, and every device then runs it" {
    const io = failing_io.spawnAfter(&.{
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

    start(session);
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
    const io = failing_io.spawnAfter(&.{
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

    net.close(session.devices.primary.sock_opt.?);
    session.devices.primary.sock_opt = null;
    try fixture.connectAlpha();
    start(session);
    try fixture.expectRunning("Other-2B");
    try std.testing.expect(!session.model_sync_required);
    try fixture.expectSpec(fixture.probes[0], "/alpha/Other-2B-Q4_0.gguf", false);
    try fixture.expectSpec(fixture.probes[0], "/alpha/Other-2B-Q4_0.gguf", true);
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
    const plan = models.planSinks(&session);
    try std.testing.expectEqual(@as(usize, 0), plan.len);
    try std.testing.expectEqualStrings(models.ssh_model_refusal, plan.refusal.?);
    // `r` must not run the model here and label the numbers as the Pi's.
    start(&session);
    try std.testing.expect(!session.host_run.isRunning());
}
