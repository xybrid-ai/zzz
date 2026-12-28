//! A comparison while the screen shows it: the thread that runs it and the
//! state both sides share.

const std = @import("std");
const proto = @import("proto");

const engine_parser = @import("../engine_parser.zig");
const comparison_screen = @import("../ui/comparison_screen.zig");
const plan_mod = @import("plan.zig");
const ProbeTransport = @import("probe_transport.zig").ProbeTransport;
const receipt_mod = @import("receipt.zig");
const result_mod = @import("result.zig");
const run = @import("run.zig");

/// Runs the coordinator on a thread of its own. The screen's thread sees of it
/// only `live`, and `result` or `failure` once this one has ended.
pub const Worker = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    plan: plan_mod.Plan,
    transport: ProbeTransport,
    live: *LiveComparison,
    result: ?result_mod.Result = null,
    failure: ?anyerror = null,

    /// Runs the comparison to its end, on the thread it is called from.
    pub fn work(self: *Worker) void {
        self.transport.busy_stop = .{ .context = self.live, .requested = LiveComparison.stopRequested };
        self.result = run.execute(
            self.gpa,
            self.arena,
            self.plan,
            self.transport.transport(),
            self.live.recorder(),
        ) catch |err| blk: {
            self.failure = err;
            break :blk null;
        };
        self.live.markFinished();
    }
};

/// The screen's state, written by the coordinator's thread and copied out by
/// the screen's, under the lock. What a copy borrows, the plan's names and the
/// receipt's path, no run changes.
pub const LiveComparison = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    view: comparison_screen.View = .{},
    stop: bool = false,
    complete: bool = false,
    receipt: *receipt_mod.Receipt,

    pub fn seed(self: *LiveComparison, plan: plan_mod.Plan) void {
        self.view.device = plan.device;
        self.view.model = plan.model_path;
        self.view.reps = plan.policy.reps;
        self.view.stat = plan.policy.stat.label();
        self.view.threads = plan.policy.threads;
        self.view.n_prompt = plan.policy.promptTokens();
        self.view.n_generate = plan.policy.n_generate;
        self.view.arm_count = @min(plan.arms.len, comparison_screen.max_arms);
        self.showReceipt();
        const cells = @as(usize, plan.policy.reps) +
            @as(usize, if (plan.policy.warmup) 1 else 0);
        for (plan.arms[0..self.view.arm_count], 0..) |arm, index| {
            self.view.arms[index] = .{
                .label = arm.label,
                .cell_count = @min(cells, comparison_screen.max_cells),
            };
        }
    }

    pub fn recorder(self: *LiveComparison) run.Recorder {
        return .{
            .context = self,
            .started = started,
            .output = output,
            .finished = finished,
            .progress = progress,
            .stop_requested = stopRequested,
        };
    }

    pub fn snapshot(self: *LiveComparison) comparison_screen.View {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.view;
    }

    /// True once the coordinator's thread has returned, whether it
    /// produced a result or an error.
    pub fn runEnded(self: *LiveComparison) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.complete;
    }

    fn markFinished(self: *LiveComparison) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.complete = true;
    }

    pub fn requestStop(self: *LiveComparison) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.stop = true;
        self.view.stopping = true;
    }

    fn showReceipt(self: *LiveComparison) void {
        self.view.receipt = if (self.receipt.dir != null) self.receipt.root else "";
        self.view.receipt_incomplete = !self.receipt.complete();
    }

    /// Call once the coordinator's thread has ended and the receipt is
    /// written.
    pub fn markDone(self: *LiveComparison, result: result_mod.Result) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.view.done = true;
        self.view.live = null;
        self.showReceipt();
        for (result.arms, 0..) |arm, index| {
            if (arm.notRun().len > 0 and !self.stop) self.view.probe_lost = true;
            if (index >= self.view.arm_count) break;
            self.view.arms[index].metrics = arm.metrics;
        }
    }

    fn started(context: *anyopaque, invocation: run.Invocation) void {
        const self: *LiveComparison = @ptrCast(@alignCast(context));
        self.receipt.recorder().started(self.receipt, invocation);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const cell = invocation.round;
        if (invocation.arm < self.view.arm_count and cell < comparison_screen.max_cells) {
            self.view.arms[invocation.arm].cells[cell] = .running;
        }
        self.view.live = .{ .arm = invocation.arm, .round = invocation.round };
    }

    fn output(
        context: *anyopaque,
        invocation: run.Invocation,
        stream: proto.RawOutput.Stream,
        bytes: []const u8,
    ) void {
        const self: *LiveComparison = @ptrCast(@alignCast(context));
        self.receipt.recorder().output(self.receipt, invocation, stream, bytes);
    }

    fn progress(
        context: *anyopaque,
        invocation: run.Invocation,
        update: engine_parser.Progress,
    ) void {
        const self: *LiveComparison = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.view.live = .{
            .arm = invocation.arm,
            .round = invocation.round,
            .phase = update.phase,
            .token_index = update.token_index,
            .tokens_total = update.tokens_total,
            .prefill_tps = update.prefill_tps,
            .decode_tps = update.decode_tps,
        };
    }

    fn finished(
        context: *anyopaque,
        invocation: run.Invocation,
        repetition: result_mod.Repetition,
    ) void {
        const self: *LiveComparison = @ptrCast(@alignCast(context));
        self.receipt.recorder().finished(self.receipt, invocation, repetition);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const cell = invocation.round;
        if (invocation.arm >= self.view.arm_count or cell >= comparison_screen.max_cells) return;
        self.view.arms[invocation.arm].cells[cell] =
            if (repetition.failure == .none) .done else .failed;
        if (repetition.failure != .none) self.view.arms[invocation.arm].failures += 1;
        self.view.live = null;
    }

    fn stopRequested(context: *anyopaque) bool {
        const self: *LiveComparison = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.stop;
    }
};

const testing = std.testing;
const fixture = @import("fixture.zig");

/// The view once every repetition of the fixture is in.
fn finishedView(receipt: *receipt_mod.Receipt) comparison_screen.View {
    var live: LiveComparison = .{ .io = testing.io, .receipt = receipt };
    live.seed(fixture.plan);
    const recorder = live.recorder();
    for (fixture.result.arms, fixture.plan.arms, 0..) |arm, planned, index| {
        for (arm.repetitions) |repetition| recorder.finished(recorder.context, .{
            .arm = index,
            .round = repetition.round,
            .argv = planned.argv,
            .environment = planned.environment,
            .timeout_ms = fixture.plan.policy.timeout_ms,
        }, repetition);
    }
    live.markDone(fixture.result);
    return live.snapshot();
}

test "the finished screen is byte for byte what it has been" {
    var receipt: receipt_mod.Receipt = .{ .gpa = testing.allocator, .io = testing.io, .root = "", .engine_ids = &.{} };
    var view = finishedView(&receipt);
    view.receipt = "/runs/example";
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try comparison_screen.draw(view, .{ .cols = 100, .rows = 30, .content_w = 92 }, &out.writer);
    try testing.expectEqualStrings(@embedFile("../testdata/comparison-screen.golden"), out.written());
}

test "the screen of a text prompt does not give a prompt length that is not used" {
    var receipt: receipt_mod.Receipt = .{ .gpa = testing.allocator, .io = testing.io, .root = "", .engine_ids = &.{} };
    var plan = fixture.plan;
    plan.policy.prompt_kind = .text;
    var live: LiveComparison = .{ .io = testing.io, .receipt = &receipt };
    live.seed(plan);
    // The usual width, and the least the layout is drawn for: that has no room
    // for the generated tokens.
    for ([_]u16{ 100, 56 }, [_][]const u8{ "4 threads, text prompt, tg32\x1b", "4 threads, text prompt\x1b" }) |cols, expected| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try comparison_screen.draw(live.snapshot(), .{ .cols = cols, .rows = 30, .content_w = cols - 5 }, &out.writer);
        errdefer std.debug.print("{d} columns\n{s}\n", .{ cols, out.written() });
        try testing.expect(std.mem.indexOf(u8, out.written(), expected) != null);
        try testing.expectEqual(null, std.mem.indexOf(u8, out.written(), "pp128"));
    }
}

test "the finished screen says that the probe was lost, unless the operator had stopped the run" {
    var receipt: receipt_mod.Receipt = .{ .gpa = testing.allocator, .io = testing.io, .root = "", .engine_ids = &.{} };
    const Case = struct { result: result_mod.Result, stopped: bool, lost: bool };
    for ([_]Case{
        .{ .result = fixture.cut_short, .stopped = false, .lost = true },
        .{ .result = fixture.cut_short, .stopped = true, .lost = false },
        .{ .result = fixture.result, .stopped = false, .lost = false },
    }) |case| {
        var live: LiveComparison = .{ .io = testing.io, .receipt = &receipt };
        live.seed(fixture.plan);
        if (case.stopped) live.requestStop();
        live.markDone(case.result);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try comparison_screen.draw(live.snapshot(), .{ .cols = 100, .rows = 30, .content_w = 92 }, &out.writer);
        errdefer std.debug.print("{s}\n", .{out.written()});
        try testing.expectEqual(case.lost, std.mem.indexOf(u8, out.written(), "ended early: the probe was lost") != null);
    }
}

test "a run's screen says from its start that the receipt is lost, and nothing while it is not" {
    for ([_]?anyerror{ error.NotDir, null }) |failure| {
        var receipt: receipt_mod.Receipt = .{ .gpa = testing.allocator, .io = testing.io, .root = "/runs/example", .engine_ids = &.{} };
        receipt.lost.set(.directory, failure);
        var live: LiveComparison = .{ .io = testing.io, .receipt = &receipt };
        live.seed(fixture.plan);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try comparison_screen.draw(live.snapshot(), .{ .cols = 100, .rows = 30, .content_w = 92 }, &out.writer);
        try testing.expectEqual(failure != null, std.mem.indexOf(u8, out.written(), "receipt") != null);
        try testing.expectEqual(failure != null, std.mem.indexOf(u8, out.written(), "not saved") != null);
        try testing.expect(std.mem.indexOf(u8, out.written(), "stop after this repetition") != null);
    }
}

test "the finished screen says when the receipt is not all there" {
    var receipt: receipt_mod.Receipt = .{ .gpa = testing.allocator, .io = testing.io, .root = "/runs/example", .engine_ids = &.{} };
    receipt.lost.set(.summary, error.NoSpaceLeft);
    var view = finishedView(&receipt);
    for ([_][]const u8{ "", "/runs/example" }, [_][]const u8{ "not saved", "incomplete, at /runs/example" }) |path, expected| {
        view.receipt = path;
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try comparison_screen.draw(view, .{ .cols = 100, .rows = 30, .content_w = 92 }, &out.writer);
        try testing.expect(std.mem.indexOf(u8, out.written(), expected) != null);
    }
}
