//! Choosing a model and getting it onto every device of the session.
//!
//! A choice is applied only once each device has the file. Until then the
//! session goes on naming the previous one, and `r` sends the new one again
//! rather than race a mixture of the two. `model_selection.zig` owns the
//! memory of both.

const builtin = @import("builtin");
const std = @import("std");
const proto = @import("proto");
const tui = @import("tuiz");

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

/// Draws the sync screen, with a spinner that moves on with every frame, and
/// remembers why adb failed the sync. It stays where it is while it is used.
pub const SyncPainter = struct {
    tick: usize = 0,
    /// For the status line, or "". Points into `reason_buf`.
    reason: []const u8 = "",
    reason_buf: [256]u8 = undefined,

    fn reporter(self: *SyncPainter) model_sync.Reporter {
        return .{ .ctx = self, .paint = paintErased, .failed = keepReason };
    }

    fn keepReason(ctx: *anyopaque, said: []const u8) void {
        const self: *SyncPainter = @ptrCast(@alignCast(ctx));
        self.reason = shortReason(&self.reason_buf, said);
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
        // A frame that cannot be drawn must not abort a sync.
        picker_screen.renderSync(shown) catch {};
    }
};

/// Cells the status line has for a reason after the keys and "model sync
/// failed", on a terminal of some 135 columns.
const reason_cells = 40;

/// The end of `said`, filtered and on one line, in `buf`. adb names the file on
/// both sides before it says what is wrong, so one that takes more than
/// `reason_cells` loses its beginning, up to a ": ". What follows the last of
/// those is kept whole, and the footer cuts it to the room there is.
fn shortReason(buf: []u8, said: []const u8) []const u8 {
    // A line break takes a byte more here than in `said`.
    const kept = buf.len - @min(std.mem.count(u8, said, "\n"), buf.len / 2);
    var line: std.Io.Writer = .fixed(buf);
    var lines = std.mem.tokenizeAny(u8, said[said.len -| kept..], "\r\n");
    while (lines.next()) |text| {
        if (line.end > 0) line.writeAll("; ") catch break;
        tui.sanitize.write(&line, text) catch break;
    }
    var reason: []const u8 = line.buffered();
    while (tui.cell.width(reason) > reason_cells) {
        const colon = std.mem.indexOf(u8, reason, ": ") orelse break;
        reason = reason[colon + 2 ..];
    }
    return reason;
}

test "a reason keeps its end, in whole clauses while there is more than one" {
    const fits = "x" ** reason_cells;
    var buf: [128]u8 = undefined;
    const Case = struct { said: []const u8, expected: []const u8 };
    for ([_]Case{
        .{ .said = "", .expected = "" },
        .{ .said = "adb: device offline", .expected = "adb: device offline" },
        .{ .said = "a: " ++ fits[3..], .expected = "a: " ++ fits[3..] },
        .{ .said = "a: b: " ++ fits[5..], .expected = "b: " ++ fits[5..] },
        .{ .said = "a: b: " ++ fits ++ "y", .expected = fits ++ "y" },
        .{ .said = fits ++ "y", .expected = fits ++ "y" },
        // Counted as they are shown: an escape has cells, and a letter one.
        .{ .said = "a: \x1b[2J" ++ fits[4..], .expected = "?[2J" ++ fits[4..] },
        .{ .said = "a: " ++ "é" ** (reason_cells - 3), .expected = "a: " ++ "é" ** (reason_cells - 3) },
        // More than the buffer holds, of which the end counts.
        .{ .said = "x" ** 200 ++ ": No space left on device", .expected = "No space left on device" },
        .{ .said = "a: " ++ "x" ** 200, .expected = "x" ** 128 },
        // What has no line of adb's own keeps every line it has room for.
        .{ .said = "No space left on device\r\nlast note", .expected = "No space left on device; last note" },
        .{ .said = "WARNING: linker: unused DT entry\n\nmkdir: '/data/models': Read-only file system", .expected = "'/data/models': Read-only file system" },
        .{ .said = "x\n" ** 100 ++ "No space left on device", .expected = "x; " ** 20 ++ "No space left on device" },
    }) |case| try std.testing.expectEqualStrings(case.expected, shortReason(&buf, case.said));
}

/// A device a chosen model goes to. `socket` is its index in the device set, or
/// null for this Mac's runner in a session without targets.
pub const Sink = struct { target: model_sync.Target, socket: ?usize };

const SinkPlan = struct {
    sinks: [model_sync.max_targets]Sink = undefined,
    len: usize = 0,
    /// Set instead of any sinks: what to tell the operator. Static text.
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
    // A session on a typed endpoint, such as `zzzbench tcp:7779`: `r` falls
    // back to the host-local runner, so that is what takes the model.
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

/// `choose` with the picker as a parameter, since the real one needs a
/// terminal.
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

    // Scanning reads the header of every GGUF there is, which takes a while on
    // a full Hugging Face cache.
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
    // `apply` has flashed why. `--model` ends the program instead.
    apply(session, plan, models[selected], &painter) catch return false;
    return true;
}

/// Select the model `--model` names, by name or path, as `m` does with the
/// picker. Its errors are returned, and end the program: a probe can have a
/// model of its own, which the next `r` would run in place of the one asked for.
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
    // A path counts before a name, and a symlink as the file it leads to.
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
    const requested = session.selection.request(session.allocator, choice) catch |err| return syncFailed(session, painter, err);
    const model = requested.model;
    // Until every device has it, `r` sends it again and starts no run.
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
    ) catch |err| return syncFailed(session, painter, err);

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

fn syncFailed(session: *Session, painter: *const SyncPainter, err: anyerror) anyerror {
    // adb's own words are on stderr, which waits until the screen is gone.
    const said = err == error.AdbCommandFailed and painter.reason.len > 0;
    session.ui.flashFmt("model sync failed: {s}", .{if (said) painter.reason else @errorName(err)});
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
                // The title bar names the primary's model.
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
/// `DIR/models/` of the endpoint it runs from.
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

test "the status line says why a phone did not take a model" {
    const gpa = std.testing.allocator;
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "Demo-1B-Q4_0.gguf", .data = SelectTest.gguf });
    const local = try tmp.dir.realPathFileAlloc(std.testing.io, "Demo-1B-Q4_0.gguf", gpa);
    defer gpa.free(local);
    var model = RunTest.model;
    model.path = local;
    model.size_bytes = SelectTest.gguf.len;
    var plan: SinkPlan = .{};
    plan.sinks[0] = .{ .target = .{ .kind = .android, .id = "test0001" }, .socket = 0 };
    plan.len = 1;
    // Its directory is made, and the model is not there: the upload is next.
    const asked = .{ "exit 0", "exit 1" };
    const paths = "'/home/example/.cache/huggingface/hub/models--example--Demo-1B-GGUF/snapshots/Demo-1B-Q4_0.gguf' to '/data/local/tmp/zzz-1a2b3c4d5e6f/models/a4e5e156ddec/Demo-1B-Q4_0.gguf.upload'";
    inline for (.{
        // It names both files before it says what is wrong.
        .{ asked ++ .{"echo \"adb: error: failed to copy " ++ paths ++ ": remote write failed: No space left on device\" >&2; exit 1"}, "No space left on device" },
        .{ asked ++ .{"printf 'adb: warning: slow\\nadb: device offline\\033[2J\\r\\n' >&2; exit 1"}, "adb: device offline?[2J" },
        // It sums up what it did all the same, and before 35.0.2 on stdout.
        .{ asked ++ .{"echo \"adb: error: failed to copy " ++ paths ++ ": remote couldn't create file: No space left on device\"; echo '/models/Demo-1B-Q4_0.gguf: 1 file pushed, 0 skipped. 7.4 MB/s (42 bytes in 0.000s)'; exit 1"}, "No space left on device" },
        // Nothing to say it with but the error.
        .{ asked ++ .{"exit 1"}, "AdbCommandFailed" },
        // The directory cannot be made.
        .{ .{"echo \"mkdir: '/data/local/tmp/zzz-1a2b3c4d5e6f/models': Read-only file system\" >&2; exit 1"}, "Read-only file system" },
    }) |case| {
        var session = Session.init(.{ .multi = .race }, &.{}, &.{}, gpa, failing_io.spawnAfter(&case[0], error.FileNotFound), "/workspace", "/nonexistent-zzzbench", &environ);
        defer session.deinit();
        var painter: SyncPainter = .{};
        try std.testing.expectError(error.ModelSyncFailed, apply(&session, plan, model, &painter));
        try std.testing.expectEqualStrings("model sync failed: " ++ case[1], session.ui.currentFlash().?);
    }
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
