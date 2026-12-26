//! Choosing a model and getting it onto every device of the session.
//!
//! A choice is applied only once each device has the file. Until then the
//! session goes on naming the previous one, and `r` sends the new one again
//! rather than race a mixture of the two. `model_selection.zig` owns the
//! memory of both.

const builtin = @import("builtin");
const std = @import("std");
const proto = @import("proto");

const device_set = @import("device_set.zig");
const engine_mod = @import("../engine.zig");
const model_catalog = @import("../model_catalog.zig");
const model_picker = @import("../model_picker.zig");
const model_sync = @import("../model_sync.zig");
const picker_screen = @import("../ui/picker_screen.zig");
const ssh_transport = @import("../ssh_transport.zig");
const tty = @import("../tty.zig");
const wire = @import("../wire.zig");
const Session = @import("session.zig").Session;

/// The model picker's answer for an SSH primary with no model target: the
/// host-local runner must not stand in for another machine.
pub const ssh_model_refusal = "model picker unavailable: no model target for this SSH device, " ++
    "and this Mac's runner cannot stand in for it";

/// Draws the sync screen on demand. Owns nothing but the spinner
/// position, so a phase that reports no measurable progress still
/// visibly moves between frames.
pub const SyncPainter = struct {
    tick: usize = 0,

    fn reporter(self: *SyncPainter) model_sync.Reporter {
        return .{ .ctx = self, .paint = paintErased };
    }

    fn paintErased(ctx: *anyopaque, status: model_sync.Status) void {
        const self: *SyncPainter = @ptrCast(@alignCast(ctx));
        self.paint(status);
    }

    pub fn paint(self: *SyncPainter, status: model_sync.Status) void {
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
pub const Sink = struct { target: model_sync.Target, socket: ?usize };

pub const SinkPlan = struct {
    sinks: [model_sync.max_targets]Sink = undefined,
    len: usize = 0,
    /// Set instead of any sinks: what to tell the operator, in the
    /// terms of the thing they would have to fix.
    refusal: ?[]const u8 = null,
};

/// Where a selection would go, or why it cannot go anywhere.
pub fn planSinks(session: *const Session) SinkPlan {
    var plan: SinkPlan = .{};
    for (session.devices.targets, 0..) |target, index| {
        if (target.kind == .unsupported) continue;
        if (!canSelectFor(session, target, index)) {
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
    if (device_set.mixesModelSupport(session.devices.targets)) {
        plan.refusal = "model picker unavailable: a manual or iOS target is in this session";
        return plan;
    }
    if (plan.len > 0) return plan;
    // An SSH primary is another machine. A model put on this Mac's
    // runner would be benchmarked here and shown as that device.
    if (ssh_transport.isSsh(session.devices.primary.endpoint)) {
        plan.refusal = ssh_model_refusal;
        return plan;
    }
    // No discovery metadata at all — a manual endpoint session
    // (`zzzbench tcp:7779`). The host-local runner is still a real
    // place to put a model, and it is exactly what `r` falls back
    // to, so the picker has to be able to configure it.
    if (session.host_run.engine_bin.len > 0) {
        plan.sinks[0] = .{ .target = .{ .kind = .host }, .socket = null };
        plan.len = 1;
        return plan;
    }
    plan.refusal = engine_mod.setup_hint;
    return plan;
}

/// True only after every target has accepted the selection. A run
/// requested through the picker must not continue on cancel or failure.
pub fn choose(session: *Session) bool {
    return chooseWith(session, model_picker.interactive);
}

// As with `runs.startWithPicker`, the terminal stays at the boundary.
fn chooseWith(session: *Session, comptime pick: fn ([]const model_catalog.Model) anyerror!usize) bool {
    if (session.isAnyRunning()) {
        session.ui.flash("finish the current benchmark before changing model");
        return false;
    }
    const plan = planSinks(session);
    if (plan.refusal) |why| {
        session.ui.flash(why);
        return false;
    }

    // Scanning maps and parses every GGUF header under three
    // roots; on a full Hugging Face cache that is long enough to
    // read as a hang if the dashboard just sits there.
    var painter: SyncPainter = .{};
    painter.paint(.{ .phase = .scanning });
    // The catalogue goes when this attempt ends, however it ends:
    // `apply` copies the one model that is kept.
    var catalogue: std.heap.ArenaAllocator = .init(session.allocator);
    defer catalogue.deinit();
    const models = model_catalog.scan(session.allocator, catalogue.allocator(), session.io, .{
        .workspace_path = session.workspace_path,
        .home = session.home,
        .config_home = session.config_home,
    }) catch |err| {
        var reason_buf: [128]u8 = undefined;
        session.ui.flashFmt("model scan failed: {s}", .{model_catalog.describeError(&reason_buf, err)});
        return false;
    };
    if (models.len == 0) {
        session.ui.flash("no models found — run `zzzbench models`");
        return false;
    }
    const selected = pick(models) catch |err| {
        if (err == error.SelectionCancelled) {
            session.ui.flash("model selection cancelled");
        } else {
            session.ui.flashFmt("model picker failed: {s}", .{@errorName(err)});
        }
        return false;
    };
    // The picker is interactive, so a failure here is a flash and
    // a return to the dashboard — unlike `--model`, which aborts.
    apply(session, plan, models[selected], &painter) catch return false;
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
pub fn chooseNamed(session: *Session, wanted: []const u8) !void {
    const plan = planSinks(session);
    if (plan.refusal) |why| {
        session.ui.flash(why);
        tty.diag("zzzbench: --model {f}: {s}\n", .{ tty.safe(wanted), why });
        return error.ModelSelectionUnavailable;
    }
    var painter: SyncPainter = .{};
    painter.paint(.{ .phase = .scanning });
    // The catalogue goes when this attempt ends, however it ends:
    // `apply` copies the one model that is kept.
    var catalogue: std.heap.ArenaAllocator = .init(session.allocator);
    defer catalogue.deinit();
    const models = model_catalog.scan(session.allocator, catalogue.allocator(), session.io, .{
        .workspace_path = session.workspace_path,
        .home = session.home,
        .config_home = session.config_home,
    }) catch |err| {
        var reason_buf: [128]u8 = undefined;
        const reason = model_catalog.describeError(&reason_buf, err);
        session.ui.flashFmt("model scan failed: {s}", .{reason});
        tty.diag("zzzbench: model scan failed: {s}\n", .{reason});
        return error.ModelScanFailed;
    };
    // A path first, resolved on both sides, so an ordinary relative
    // path works and a symlink and its target are one answer.
    const model = switch (try model_catalog.select(session.allocator, session.io, std.Io.Dir.cwd(), models, wanted)) {
        .found => |found| found,
        .ambiguous => {
            session.ui.flashFmt("'{s}' matches more than one model", .{wanted});
            tty.diag("zzzbench: --model '{f}' matches more than one model:\n{f}", .{
                tty.safe(wanted),
                model_catalog.candidates(models, wanted),
            });
            return error.ModelAmbiguous;
        },
        .none => {
            session.ui.flashFmt("no model matches '{s}'", .{wanted});
            tty.diag(
                "zzzbench: --model '{f}' matched no model.\n" ++
                    "  `zzzbench models` lists them.\n",
                .{tty.safe(wanted)},
            );
            return error.ModelNotFound;
        },
    };
    try apply(session, plan, model, &painter);
}

/// Put `choice` on every device in `plan` and run it from now on. It is
/// copied first, so it may come from a catalogue the caller frees or be
/// `selection.current()`; the caller must not use it after.
pub fn apply(
    session: *Session,
    plan: SinkPlan,
    choice: model_catalog.Model,
    painter: *SyncPainter,
) !void {
    if (choice.unavailableReason()) |reason| {
        session.ui.flashFmt("{s}: {s}", .{ choice.name, reason });
        tty.diag("zzzbench: {f}: {s}\n", .{ tty.safe(choice.name), reason });
        return error.UnsupportedDecodeModel;
    }
    const requested = session.selection.request(session.allocator, choice) catch |err| return syncFailed(session, err);
    const model = requested.model;
    // Keep the requested choice across a partial sync failure. Until all
    // devices accept it, r retries this selection instead of racing a
    // mixture of the old and new models.
    session.model_sync_required = true;
    var targets: [model_sync.max_targets]model_sync.Target = undefined;
    for (plan.sinks[0..plan.len], 0..) |sink, i| targets[i] = syncTarget(session, sink);
    requested.prepared = model_sync.prepare(
        session.allocator,
        requested.arena.allocator(),
        session.io,
        session.workspace_path,
        session.cache_root,
        targets[0..plan.len],
        model,
        painter.reporter(),
    ) catch |err| return syncFailed(session, err);

    painter.paint(.{ .phase = .pointing, .model = model.name });
    adopt(session, plan);
    for (plan.sinks[0..plan.len]) |sink| {
        if (sink.target.kind == .host) continue;
        const socket = sink.socket.?;
        configureRemote(session, socket, session.devices.model_paths[socket]) catch |err| {
            session.ui.flashFmt("model select failed: {s}", .{@errorName(err)});
            tty.diag("zzzbench: model select failed: {s}\n", .{@errorName(err)});
            return error.ModelSelectFailed;
        };
    }
    session.model_sync_required = false;
    session.ui.flashFmt("model selected: {s}", .{model.name});
}

fn syncFailed(session: *Session, err: anyerror) anyerror {
    session.ui.flashFmt("model sync failed: {s}", .{@errorName(err)});
    tty.diag("zzzbench: model sync failed: {s}\n", .{@errorName(err)});
    return error.ModelSyncFailed;
}

/// Point every field that names a model at the requested one, which every
/// device in `plan` has, and only then free the one it replaces. Nothing
/// here can fail, so the session is never left between the two.
///
/// No field is missed. Every path is reset, and the fields a host sink
/// sets borrow from a selection only while the host is one of the
/// devices: `devices.replace`, which can take it out, resets them.
fn adopt(session: *Session, plan: SinkPlan) void {
    const requested = session.selection.requested.?;
    session.devices.model_paths = @splat("");
    for (plan.sinks[0..plan.len], requested.prepared.paths[0..plan.len]) |sink, path| {
        switch (sink.target.kind) {
            .host => {
                session.host_run.engine_model = path;
                // The title bar names the *primary*. A host peer
                // sharing that field would relabel the phone.
                if (sink.socket == null or sink.socket.? == 0) {
                    session.fallback_model_name = requested.model.name;
                    session.engine.model = requested.model.name;
                }
            },
            .android, .ssh => session.devices.model_paths[sink.socket.?] = path,
            .unsupported => unreachable,
        }
    }
    if (session.selection.applied) |replaced| std.debug.assert(session.host_run.engine_model.ptr != replaced.model.path.ptr);
    session.selection.apply();
}

/// What model sync is handed for a sink. An SSH device's models go to
/// the endpoint it runs from — `DIR/models/`, beside its probe —
/// whether setup staged it or the operator typed the directory.
fn syncTarget(session: *const Session, sink: Sink) model_sync.Target {
    if (sink.target.kind != .ssh) return sink.target;
    const index = sink.socket orelse return sink.target;
    const endpoint = session.devices.endpointFor(index);
    return .{ .kind = .ssh, .id = device_set.deviceId(endpoint), .endpoint = endpoint };
}

fn canSelectFor(session: *const Session, target: model_sync.Target, index: usize) bool {
    return switch (target.kind) {
        .host => session.host_run.engine_bin.len > 0,
        .unsupported => false,
        .android, .ssh => if (session.devices.helloFor(index)) |hello|
            hello.has_engine == 1 and hello.proto_version >= proto.run_spec_min_version
        else
            false,
    };
}

fn configureRemote(session: *Session, index: usize, model_path: []const u8) !void {
    const fd = session.devices.socketFor(index) orelse return error.ProbeDisconnected;
    const policy = session.devices.policyFor(index);
    try wire.sendRunSpec(fd, .{
        .model = model_path,
        .prompt = session.prompt,
        .threads = policy.threads,
        .n_prompt = policy.n_prompt,
        .n_generate = policy.n_generate,
        .kernel = @intFromEnum(policy.kernel),
    });
}

const failing_io = @import("../failing_io.zig");
const test_support = @import("test_support.zig");
const Peer = @import("../peer.zig").Peer;
const RunTest = test_support.RunTest;
const SelectTest = test_support.SelectTest;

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
    var painter: SyncPainter = .{};
    try std.testing.expectError(error.UnsupportedDecodeModel, apply(&session, .{}, model, &painter));
    try std.testing.expectEqualStrings("/models/working.gguf", session.host_run.engine_model);
    try std.testing.expect(!session.model_sync_required);
    try std.testing.expect(session.selection.current() == null);
    try std.testing.expect(std.mem.indexOf(u8, session.ui.currentFlash().?, "Embedding model") != null);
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
    var painter: SyncPainter = .{};
    var plan: SinkPlan = .{};
    plan.sinks[0] = .{ .target = .{ .kind = .android, .id = "unreachable-test-device" }, .socket = 0 };
    plan.len = 1;
    try std.testing.expectError(error.ModelSyncFailed, apply(&session, plan, model, &painter));
    try std.testing.expectEqualStrings(model.path, session.selection.current().?.path);
    try std.testing.expect(!session.hasRunModel());
}

/// Change the model of a session whose memory comes from `gpa`. A failure must
/// leave the devices on the model they have.
fn changeModel(gpa: std.mem.Allocator) !void {
    const io = failing_io.spawnAfter(&.{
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
    const failing_allocator = @import("../failing_allocator.zig");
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
    try chooseNamed(&session, "First-1B");
    const one = counting.allocated_bytes - counting.freed_bytes;
    for (0..6) |i| {
        const name = if (i % 2 == 0) "Other-2B" else "Third-3B";
        try chooseNamed(&session, name);
        try std.testing.expectEqualStrings(name, session.engine.model);
        // A probe that names no model leaves the title on this one.
        session.adoptHelloModelName();
        try std.testing.expectEqualStrings(name, session.engine.model);
        try std.testing.expectEqualStrings(name, session.selection.current().?.name);
        try std.testing.expectEqual(one, counting.allocated_bytes - counting.freed_bytes);
    }
    // A name nobody has is not a choice.
    try std.testing.expectError(error.ModelNotFound, chooseNamed(&session, "Fourth"));
    try std.testing.expectEqualStrings("Third-3B", session.engine.model);
    try std.testing.expectEqual(one, counting.allocated_bytes - counting.freed_bytes);
}

test "a --model that names no one file is refused in one message, on lines of its own" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "fixtures/models");
    for ([_][]const u8{ "Demo-1B-Q4_0", "Demo-1B-Q8_0" }) |name| {
        var path_buf: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "fixtures/models/{s}.gguf", .{name});
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = SelectTest.gguf });
    }
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var session = Session.init(.{ .engine_bin = "/host/engine" }, &.{}, RunTest.targets[0..1], std.testing.allocator, std.testing.io, root, "/cache", &environ);
    defer session.deinit();

    var stderr: @import("../stand_in.zig").Stderr = try .begin();
    defer stderr.deinit();
    const ambiguous = chooseNamed(&session, "Demo-1B");
    const missing = chooseNamed(&session, "\x1b[2J\nzzzbench: ready");
    const said = try stderr.take();
    try std.testing.expectError(error.ModelAmbiguous, ambiguous);
    try std.testing.expectError(error.ModelNotFound, missing);
    const expected = try std.fmt.allocPrint(std.testing.allocator,
        \\zzzbench: --model 'Demo-1B' matches more than one model:
        \\  {0s}/fixtures/models/Demo-1B-Q4_0.gguf
        \\  {0s}/fixtures/models/Demo-1B-Q8_0.gguf
        \\  Pass a listed path or a unique file name to choose one.
        \\zzzbench: --model '?[2J?zzzbench: ready' matched no model.
        \\  `zzzbench models` lists them.
        \\
    , .{root});
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, said);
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
    const io = failing_io.spawnAfter(&.{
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
    try std.testing.expect(!chooseWith(session, Picker.cancel));
    try std.testing.expectEqualStrings("model selection cancelled", session.ui.currentFlash().?);
    try std.testing.expect(session.selection.current() == null);
    try std.testing.expect(!session.model_sync_required);
    try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);

    try std.testing.expect(chooseWith(session, Picker.last));
    const held = counting.allocated_bytes - counting.freed_bytes;
    try std.testing.expect(!chooseWith(session, Picker.cancel));
    try fixture.expectRunning("Other-2B");
    try fixture.expectChosen("Other-2B");
    try std.testing.expect(session.hasRunModel());
    try std.testing.expectEqual(held, counting.allocated_bytes - counting.freed_bytes);

    // Cancelled while another choice waits for a retry: it still does.
    try std.testing.expectError(error.ModelSyncFailed, fixture.choose("First-1B"));
    try std.testing.expect(!chooseWith(session, Picker.cancel));
    try fixture.expectRunning("Other-2B");
    try fixture.expectChosen("First-1B");
    try std.testing.expect(session.model_sync_required);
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
    try std.testing.expect(session.devices.needsPreparing(1));
    try std.testing.expect(!session.devices.needsPreparing(2));
    // Either way, models go to the directory the endpoint names.
    const typed = syncTarget(&session, .{ .target = targets[2], .socket = 2 });
    try std.testing.expectEqual(model_sync.Kind.ssh, typed.kind);
    try std.testing.expectEqualStrings("ssh:example", typed.id);
    try std.testing.expectEqualStrings("ssh:example:/srv/zzz", typed.endpoint);
    const staged = syncTarget(&session, .{ .target = targets[1], .socket = 1 });
    try std.testing.expectEqualStrings("ssh:pi:/home/pi/.cache/zzzbench/zzz-1a2b3c4d5e6f", staged.endpoint);
}
