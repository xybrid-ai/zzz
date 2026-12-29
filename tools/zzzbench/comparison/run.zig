//! The comparison coordinator. What makes two engines' numbers comparable is
//! decided here, in `plan.zig` and in `aggregate.zig`, never by an adapter:
//! repetitions, statistic and order are the same for every engine.
//!
//! 1. **One warm-up per engine, excluded.** The first run on a device pays for
//!    the page cache and the clock ramp.
//! 2. **Round-major rotating order.** Every engine runs once in a round, so a
//!    device that slows down over a session slows all of them.
//! 3. **No aggregate from a partial sample.** After a failed repetition the
//!    others still run, for diagnosis, but its engine gets no number. A lost
//!    probe ends the comparison, since nothing can run after it.

const std = @import("std");
const proto = @import("proto");

const engine_manifest = @import("../engine_manifest.zig");
const engine_parser = @import("../engine_parser.zig");
const exec_client = @import("../exec_client.zig");
const aggregate = @import("aggregate.zig");
const plan_mod = @import("plan.zig");
const result_mod = @import("result.zig");

/// Enough for a summary adapter's whole output; the streaming parser
/// only ever needs one frame of it.
const parse_buffer_bytes: usize = 256 * 1024;

/// One process the coordinator wants run. The transport turns this into
/// bytes on a probe socket (or, in tests, into canned output).
pub const Invocation = struct {
    arm: usize,
    /// 0 is the warm-up.
    round: u8,
    argv: []const []const u8,
    environment: []const []const u8,
    timeout_ms: u32,
};

/// How a repetition is run: on a probe, or in a test without a device.
///
/// A repetition is over when `execute` returns. Its sink can still be called,
/// from the same thread, while the comparison's arena lives; the bytes are
/// dropped.
///
/// An error of `execute` says that no other repetition can run on the
/// transport either, except for `error.RequestTooLarge`, which is about the
/// one request. `error.OutOfMemory` is the comparison's own.
pub const Transport = struct {
    context: *anyopaque,
    execute: *const fn (
        context: *anyopaque,
        invocation: Invocation,
        sink: exec_client.Sink,
    ) anyerror!exec_client.Outcome,
};

/// Watches the run, for the receipt and the screen. None of these calls can
/// fail it: a receipt that cannot be written is reported at the end.
pub const Recorder = struct {
    context: *anyopaque,
    started: *const fn (context: *anyopaque, invocation: Invocation) void = noopStarted,
    output: *const fn (
        context: *anyopaque,
        invocation: Invocation,
        stream: proto.RawOutput.Stream,
        bytes: []const u8,
    ) void = noopOutput,
    finished: *const fn (context: *anyopaque, invocation: Invocation, repetition: result_mod.Repetition) void = noopFinished,
    /// Progress of a streaming adapter during a run. Summary adapters report
    /// none.
    progress: *const fn (context: *anyopaque, invocation: Invocation, update: engine_parser.Progress) void = noopProgress,
    /// Asked before each repetition. Stopping leaves the repetitions
    /// that did not happen marked `not_run`, so the arm publishes no
    /// aggregate rather than a shorter one.
    stop_requested: *const fn (context: *anyopaque) bool = noopStop,

    fn noopStarted(_: *anyopaque, _: Invocation) void {}
    fn noopProgress(_: *anyopaque, _: Invocation, _: engine_parser.Progress) void {}
    fn noopStop(_: *anyopaque) bool {
        return false;
    }
    fn noopOutput(_: *anyopaque, _: Invocation, _: proto.RawOutput.Stream, _: []const u8) void {}
    fn noopFinished(_: *anyopaque, _: Invocation, _: result_mod.Repetition) void {}
};

/// Run every repetition of `plan`, in order, on the calling thread.
///
/// The result is allocated in `arena` and borrows its names from `plan`.
/// `gpa` holds what only running needs, and gets all of it back before this
/// returns, whether with a result or an error.
pub fn execute(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    plan: plan_mod.Plan,
    transport: Transport,
    recorder: ?Recorder,
) !result_mod.Result {
    if (plan.arms.len == 0) return error.NoArms;
    if (plan.arms.len > plan_mod.arms_max) return error.TooManyArms;
    if (plan.policy.reps == 0 or plan.policy.reps > plan_mod.reps_max) return error.BadRepetitionCount;

    const first_round: u8 = if (plan.policy.warmup) 0 else 1;
    var arms = try arena.alloc(result_mod.ArmResult, plan.arms.len);
    for (plan.arms, 0..) |arm, index| {
        const count = plan.policy.reps + @as(usize, if (plan.policy.warmup) 1 else 0);
        const repetitions = try arena.alloc(result_mod.Repetition, count);
        // A comparison that is stopped is still written out, so each repetition
        // counts as not run until it has.
        for (repetitions, 0..) |*repetition, slot| {
            const round: u8 = @intCast(slot + @as(usize, if (plan.policy.warmup) 0 else 1));
            repetition.* = .{
                .round = round,
                .measured = round > 0,
                .failure = .not_run,
                .reason = "not run",
            };
        }
        arms[index] = .{
            .id = arm.id,
            .label = arm.label,
            .fidelity = arm.fidelity,
            .repetitions = repetitions,
        };
    }
    var written = try arena.alloc(usize, plan.arms.len);
    @memset(written, 0);

    // Each repetition's output overwrites the last one's, and the final one's
    // is freed here. So nothing a repetition keeps may point into it: a sample
    // is numbers, and a reason is static or built in `arena`.
    const parse_buffer = try gpa.alloc(u8, parse_buffer_bytes);
    defer gpa.free(parse_buffer);

    var round: u8 = first_round;
    rounds: while (round <= plan.policy.reps) : (round += 1) {
        for (0..plan.arms.len) |slot| {
            const index = plan_mod.armForSlot(plan.arms.len, round, slot);
            const arm = plan.arms[index];
            const invocation: Invocation = .{
                .arm = index,
                .round = round,
                .argv = arm.argv,
                .environment = arm.environment,
                .timeout_ms = plan.policy.timeout_ms,
            };
            if (recorder) |watch| {
                if (watch.stop_requested(watch.context)) break :rounds;
                watch.started(watch.context, invocation);
            }
            var probe_lost = false;
            const repetition = try runOnce(gpa, arena, parse_buffer, plan, arm, invocation, transport, recorder, &probe_lost);
            arms[index].repetitions[written[index]] = repetition;
            written[index] += 1;
            if (recorder) |watch| watch.finished(watch.context, invocation, repetition);
            if (probe_lost) break :rounds;
        }
    }

    aggregate.apply(arms, plan);
    return .{
        .run_id = plan.run_id,
        .device = plan.device,
        .model_path = plan.model_path,
        .model_sha256 = plan.model_sha256,
        .policy = plan.policy,
        .conditions = plan.conditions,
        .arms = arms,
    };
}

fn runOnce(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    parse_buffer: []u8,
    plan: plan_mod.Plan,
    arm: plan_mod.ArmPlan,
    invocation: Invocation,
    transport: Transport,
    recorder: ?Recorder,
    probe_lost: *bool,
) !result_mod.Repetition {
    var parser: engine_parser.Parser = .init(arm.parser, arm.metrics, .{
        .n_prompt = plan.policy.n_prompt,
        .n_generate = plan.policy.n_generate,
        .depth = requestedDepth(arm, plan.policy),
    }, parse_buffer);

    // In the arena, so that a sink used after its repetition still finds it.
    const feed = try arena.create(ParserSink);
    feed.* = .{
        .parser = &parser,
        .recorder = recorder,
        .invocation = invocation,
    };
    defer feed.parser = null;
    const outcome = transport.execute(transport.context, invocation, feed.sink()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            probe_lost.* = err != error.RequestTooLarge;
            return .{
                .round = invocation.round,
                .measured = invocation.round > 0,
                .failure = .transport,
                .reason = @errorName(err),
            };
        },
    };

    var repetition: result_mod.Repetition = .{
        .round = invocation.round,
        .measured = invocation.round > 0,
        .reason = @tagName(outcome.reason),
        .exit_code = outcome.exit_code,
        .elapsed_ns = outcome.elapsed_ns,
        .stdout_bytes = outcome.stdout_bytes,
        .stderr_bytes = outcome.stderr_bytes,
        .telemetry = outcome.telemetry,
        .metrics = outcome.metrics,
    };
    if (!outcome.succeeded()) {
        repetition.failure = switch (outcome.kind) {
            .rejected => .rejected,
            .cancelled => .cancelled,
            else => switch (outcome.reason) {
                .timeout => .timeout,
                .output_limit => .output_too_large,
                else => .nonzero_exit,
            },
        };
        return repetition;
    }
    if (!outcome.outputComplete()) {
        repetition.failure = .incomplete_output;
        repetition.reason = "output chunks missing, repeated or out of order";
        return repetition;
    }

    // Freed with the repetition, keeping nothing for the next one: a parsed
    // document can take over a hundred times the memory of its text.
    var document: std.heap.ArenaAllocator = .init(gpa);
    defer document.deinit();
    repetition.sample = parser.finish(outcome.exit_code, document.allocator()) catch |e| {
        repetition.failure = switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NonZeroExit => .nonzero_exit,
            error.NoResult => .no_result,
            error.AmbiguousRows => blk: {
                repetition.reason = "ambiguous rows";
                break :blk .no_result;
            },
            error.Malformed => .malformed,
            error.OutputTooLarge => .output_too_large,
        };
        return repetition;
    };
    if (plan.conditions == .linux) {
        if (try conditionsReason(arena, outcome.telemetry)) |reason| {
            repetition.failure = .conditions;
            repetition.reason = reason;
        }
    }
    return repetition;
}

/// Why a Linux device's state voids a run measured on it, or null. A run
/// is void if any of these held:
/// - a throttle bit was set at any sample;
/// - a bit was set between samples, seen only as a new "since boot" bit;
/// - pages were swapped out: memory pressure while it ran. Pages swapped
///   in alone are recorded but void nothing; they are mostly what an
///   earlier pressure pushed out, returning to processes that woke, and
///   each run's engine is a fresh process none of whose pages were out;
/// - the device has the firmware interface but would not show it, or a
///   read of it failed, because unknown is never clean;
/// - no frame arrived while it ran, for the same reason. The probe promises
///   one just before the end, so a run too short for any other has that one.
fn conditionsReason(arena: std.mem.Allocator, seen: exec_client.Telemetry) error{OutOfMemory}!?[]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    writeConditions(&text, seen) catch |err| switch (err) {
        // The only way growing memory fails to take a write.
        error.WriteFailed => return error.OutOfMemory,
    };
    return if (text.written().len == 0) null else text.written();
}

/// Each condition `conditionsReason` lists, joined by semicolons.
fn writeConditions(text: *std.Io.Writer.Allocating, seen: exec_client.Telemetry) !void {
    const out = &text.writer;
    if (seen.firmware_now != 0) {
        try out.writeAll("firmware reported ");
        try firmwareNames(out, seen.firmware_now);
    }
    const between = seen.firmwareNew() & ~seen.firmware_now;
    if (between != 0) {
        if (text.written().len > 0) try out.writeAll("; ");
        try out.writeAll("firmware reported between samples ");
        try firmwareNames(out, between);
    }
    if (seen.swapped_out) {
        if (text.written().len > 0) try out.writeAll("; ");
        try out.writeAll("pages swapped out");
    }
    if (seen.firmware_unreadable) {
        if (text.written().len > 0) try out.writeAll("; ");
        try out.writeAll("throttle state unknown: the probe's user cannot open the firmware (/dev/vcio_gencmd or /dev/vcio; on Raspberry Pi OS, add it to the video group)");
    }
    if (seen.firmware_read_failed) {
        if (text.written().len > 0) try out.writeAll("; ");
        try out.writeAll("throttle state unknown: a firmware read failed");
    }
    if (seen.samples == 0) {
        if (text.written().len > 0) try out.writeAll("; ");
        try out.writeAll("device state unknown: the probe sent no telemetry while it ran");
    }
}

fn firmwareNames(out: *std.Io.Writer, bits: u8) !void {
    const names = [_]struct { bit: u8, name: []const u8 }{
        .{ .bit = proto.firmware_under_voltage, .name = "under-voltage" },
        .{ .bit = proto.firmware_arm_capped, .name = "ARM frequency capped" },
        .{ .bit = proto.firmware_throttled, .name = "throttled" },
        .{ .bit = proto.firmware_soft_temp_limit, .name = "soft temperature limit" },
    };
    var first = true;
    for (names) |entry| {
        if (bits & entry.bit == 0) continue;
        if (!first) try out.writeAll(", ");
        try out.writeAll(entry.name);
        first = false;
    }
}

/// Passes one run's bytes to the recorder as they are, and its stdout to the
/// parser. stderr is not parsed: engines print progress there.
const ParserSink = struct {
    /// Null once the repetition is over. Whatever arrives then belongs to no
    /// repetition: the parse buffer is the next one's.
    parser: ?*engine_parser.Parser,
    recorder: ?Recorder,
    invocation: Invocation,
    last_progress: ?engine_parser.Progress = null,

    fn sink(self: *ParserSink) exec_client.Sink {
        return .{ .context = self, .write = write };
    }

    fn write(context: *anyopaque, stream: proto.RawOutput.Stream, bytes: []const u8) void {
        const self: *ParserSink = @ptrCast(@alignCast(context));
        const parser = self.parser orelse return;
        if (stream == .stdout) parser.push(bytes);
        if (self.recorder) |watch| {
            watch.output(watch.context, self.invocation, stream, bytes);
            // Null for a summary adapter.
            if (parser.latest) |update| {
                if (!std.meta.eql(self.last_progress, update)) {
                    self.last_progress = update;
                    watch.progress(watch.context, self.invocation, update);
                }
            }
        }
    }
};

fn requestedDepth(arm: plan_mod.ArmPlan, policy: plan_mod.Policy) ?u32 {
    switch (arm.profile) {
        .llama_empty => return 0,
        .llama_depth => return policy.n_prompt,
        else => {},
    }
    if (arm.parser != .llama_bench_json) return null;
    // A custom invocation can still identify the intended raw row.
    var depth: ?u32 = null;
    for (arm.argv, 0..) |arg, i| {
        if (!std.mem.eql(u8, arg, "-d") and !std.mem.eql(u8, arg, "--depth")) continue;
        if (depth != null or i + 1 == arm.argv.len) return null;
        depth = std.fmt.parseInt(u32, arm.argv[i + 1], 10) catch return null;
    }
    return depth;
}

const testing = std.testing;
const json_mod = @import("json.zig");

/// A transport that answers with canned output.
const FakeTransport = struct {
    /// What a probe reports of a device with nothing wrong.
    const clean: exec_client.Telemetry = .{ .samples = 1 };

    /// tok/s the arm reports on each round; index 0 is the warm-up.
    prefill: [2][]const f64,
    decode: [2][]const f64,
    fail_round: ?u8 = null,
    fail_arm: usize = 0,
    /// This arm's output on `gap_round` parses, but a chunk went missing.
    gap_arm: ?usize = null,
    gap_round: u8 = 0,
    /// Stands in for an engine whose output carries no prefill number.
    omit_prefill_arm: ?usize = null,
    /// Stands in for a streaming adapter: this arm answers with real
    /// `EngineReport` frames instead of a JSON summary.
    stream_binary_arm: ?usize = null,
    /// Device conditions this arm reports on `conditions_round`; in every
    /// other repetition the probe finds nothing wrong.
    conditions_arm: ?usize = null,
    conditions_round: u8 = 0,
    conditions: exec_client.Telemetry = .{},
    order: std.ArrayList([]const u8) = .empty,

    fn transport(self: *FakeTransport) Transport {
        return .{ .context = self, .execute = FakeTransport.execute };
    }

    fn deinit(self: *FakeTransport) void {
        for (self.order.items) |item| testing.allocator.free(item);
        self.order.deinit(testing.allocator);
    }

    fn execute(
        context: *anyopaque,
        invocation: Invocation,
        sink: exec_client.Sink,
    ) anyerror!exec_client.Outcome {
        const self: *FakeTransport = @ptrCast(@alignCast(context));
        const label = try std.fmt.allocPrint(
            testing.allocator,
            "{d}:{d}",
            .{ invocation.round, invocation.arm },
        );
        try self.order.append(testing.allocator, label);

        if (self.fail_round) |round| {
            if (round == invocation.round and invocation.arm == self.fail_arm) {
                return .{ .kind = .exited, .reason = .none, .exit_code = 1 };
            }
        }

        if (self.stream_binary_arm == invocation.arm) {
            const decode: f32 = @floatCast(self.decode[invocation.arm][invocation.round]);
            const prefill: f32 = @floatCast(self.prefill[invocation.arm][invocation.round]);
            for ([_]u8{ 1, 2 }) |phase| {
                const report = proto.EngineReport{
                    .phase = phase,
                    .ts_ns = 1,
                    .token_index = phase,
                    .tokens_total = 2,
                    .decode_tok_s = decode,
                    .prefill_tok_s = prefill,
                };
                const bytes: *const [@sizeOf(proto.EngineReport)]u8 = @ptrCast(&report);
                sink.write(sink.context, .stdout, bytes);
            }
            return .{ .kind = .exited, .reason = .none, .exit_code = 0, .telemetry = clean };
        }

        var buf: [256]u8 = undefined;
        const omit_prefill = self.omit_prefill_arm == invocation.arm;
        const body = if (omit_prefill) try std.fmt.bufPrint(
            &buf,
            "{{\"decode_tps\": {d}}}",
            .{self.decode[invocation.arm][invocation.round]},
        ) else try std.fmt.bufPrint(
            &buf,
            "{{\"prefill_tps\": {d}, \"decode_tps\": {d}}}",
            .{
                self.prefill[invocation.arm][invocation.round],
                self.decode[invocation.arm][invocation.round],
            },
        );
        // In two chunks, which the parser has to join.
        sink.write(sink.context, .stdout, body[0 .. body.len / 2]);
        sink.write(sink.context, .stdout, body[body.len / 2 ..]);
        sink.write(sink.context, .stderr, "loading\n");
        const reported = self.conditions_arm == invocation.arm and self.conditions_round == invocation.round;
        return .{
            .kind = .exited,
            .reason = .none,
            .exit_code = 0,
            .stdout_bytes = body.len,
            .out_of_order = if (self.gap_arm == invocation.arm and self.gap_round == invocation.round) 1 else 0,
            .telemetry = if (reported) self.conditions else clean,
        };
    }
};

fn testPlan(policy: plan_mod.Policy) plan_mod.Plan {
    return .{
        .run_id = 1,
        .device = "test-device",
        .model_path = "/tmp/model.gguf",
        .model_sha256 = "deadbeef",
        .policy = policy,
        .arms = &.{
            .{
                .id = "zzz",
                .label = "zzz",
                .parser = .json_object,
                .fidelity = .streaming,
                .metrics = .{ .prefill = "prefill_tps", .decode = "decode_tps" },
                .argv = &.{"zzz"},
            },
            .{
                .id = "llamacpp",
                .label = "llama.cpp",
                .parser = .json_object,
                .fidelity = .summary,
                .metrics = .{ .prefill = "prefill_tps", .decode = "decode_tps" },
                .argv = &.{"llama-bench"},
            },
        },
    };
}

test "the warm-up runs, is recorded, and is never aggregated" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeTransport = .{
        // With the warm-up in it the mean would not be 100 and 50.
        .prefill = .{ &.{ 10, 90, 100, 110 }, &.{ 5, 45, 50, 55 } },
        .decode = .{ &.{ 1, 9, 10, 11 }, &.{ 2, 4, 5, 6 } },
    };
    defer fake.deinit();

    const result = try execute(
        testing.allocator,
        arena.allocator(),
        testPlan(.{ .reps = 3, .warmup = true, .stat = .mean }),
        fake.transport(),
        null,
    );

    try testing.expectEqual(@as(usize, 8), fake.order.items.len);
    try testing.expectEqualStrings("0:0", fake.order.items[0]);
    try testing.expectEqualStrings("0:1", fake.order.items[1]);
    // Round 2 rotates: llama.cpp goes first.
    try testing.expectEqualStrings("2:1", fake.order.items[4]);
    try testing.expectEqualStrings("2:0", fake.order.items[5]);

    try testing.expect(result.arms[0].complete);
    try testing.expectEqual(@as(?f64, 100), result.arms[0].metrics.get(.prefill).tps);
    try testing.expectEqual(@as(?f64, 10), result.arms[0].metrics.get(.decode).tps);
    try testing.expectEqual(@as(?f64, 50), result.arms[1].metrics.get(.prefill).tps);
    try testing.expectEqual(@as(?f64, 5), result.arms[1].metrics.get(.decode).tps);

    // Generic mapped fields carry no evidence of comparable work.
    try testing.expectEqual(@as(?f64, null), result.arms[0].metrics.get(.decode).ratio);
    try testing.expectEqual(@as(?f64, null), result.arms[1].metrics.get(.decode).ratio);
    try testing.expectEqual(@as(?f64, null), result.arms[1].metrics.get(.prefill).ratio);

    // The warm-up is in the receipt, marked as not measured.
    try testing.expectEqual(@as(u8, 0), result.arms[0].repetitions[0].round);
    try testing.expect(!result.arms[0].repetitions[0].measured);
    try testing.expectEqual(@as(?f64, 10), result.arms[0].repetitions[0].sample.prefill_tps);
}

test "one failed repetition costs that arm its aggregate, not the run" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeTransport = .{
        .prefill = .{ &.{ 10, 90, 100, 110 }, &.{ 5, 45, 50, 55 } },
        .decode = .{ &.{ 1, 9, 10, 11 }, &.{ 2, 4, 5, 6 } },
        .fail_round = 2,
        .fail_arm = 1,
    };
    defer fake.deinit();

    const result = try execute(
        testing.allocator,
        arena.allocator(),
        testPlan(.{ .reps = 3, .warmup = true, .stat = .mean }),
        fake.transport(),
        null,
    );

    // Every arm still ran every round.
    try testing.expectEqual(@as(usize, 8), fake.order.items.len);
    try testing.expect(result.arms[0].complete);
    try testing.expect(!result.arms[1].complete);
    // Two good repetitions out of three is not a two-repetition result.
    try testing.expectEqual(@as(?f64, null), result.arms[1].metrics.get(.decode).tps);
    try testing.expectEqual(@as(?f64, null), result.arms[1].metrics.get(.decode).ratio);
    try testing.expectEqual(result_mod.Failure.nonzero_exit, result.arms[1].repetitions[2].failure);
}

test "on a Linux device a throttled repetition is void; its numbers stay in the receipt" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeTransport = .{
        .prefill = .{ &.{ 10, 90, 100, 110 }, &.{ 5, 45, 50, 55 } },
        .decode = .{ &.{ 1, 9, 10, 11 }, &.{ 2, 4, 5, 6 } },
        .conditions_arm = 1,
        .conditions_round = 2,
        .conditions = .{ .samples = 40, .firmware_samples = 40, .firmware_now = proto.firmware_soft_temp_limit },
    };
    defer fake.deinit();

    var plan = testPlan(.{ .reps = 3, .warmup = true, .stat = .mean });
    plan.conditions = .linux;
    const result = try execute(testing.allocator, arena.allocator(), plan, fake.transport(), null);

    try testing.expect(result.arms[0].complete);
    try testing.expect(!result.arms[1].complete);
    try testing.expectEqual(@as(?f64, null), result.arms[1].metrics.get(.decode).tps);
    const throttled = result.arms[1].repetitions[2];
    try testing.expectEqual(result_mod.Failure.conditions, throttled.failure);
    try testing.expectEqualStrings("firmware reported soft temperature limit", throttled.reason);
    // What the engine measured is kept, so the receipt shows the cost.
    try testing.expectEqual(@as(?f64, 5), throttled.sample.decode_tps);

    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    try json_mod.writeResult(&output.writer, result);
    const text = output.written();
    try testing.expect(std.mem.indexOf(u8, text, "\"conditions\": \"linux\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"failure\": \"conditions\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"throttle_now\": \"0x8\"") != null);
}

test "a voided repetition does not upset the next one's streaming parse" {
    // Both arms parse in one buffer, and the void repetition's reason is
    // built between two uses of it.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeTransport = .{
        .prefill = .{ &.{ 10, 90, 100, 110 }, &.{ 5, 45, 50, 55 } },
        .decode = .{ &.{ 1, 9, 10, 11 }, &.{ 2, 4, 5, 6 } },
        .stream_binary_arm = 0,
        .conditions_arm = 1,
        .conditions_round = 1,
        .conditions = .{ .samples = 20, .swap_samples = 20, .swapped_out = true },
    };
    defer fake.deinit();

    var plan = testPlan(.{ .n_generate = 2, .reps = 3, .warmup = true, .stat = .mean });
    var arms = [_]plan_mod.ArmPlan{ plan.arms[0], plan.arms[1] };
    arms[0].parser = .zzz_binary;
    plan.arms = &arms;
    plan.conditions = .linux;
    const result = try execute(testing.allocator, arena.allocator(), plan, fake.transport(), null);
    try testing.expectEqualStrings("pages swapped out", result.arms[1].repetitions[1].reason);
    try testing.expect(result.arms[0].complete);
    try testing.expectEqual(@as(?f64, 10), result.arms[0].metrics.get(.decode).tps);
}

test "an Android device's repetitions are not judged on the same conditions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeTransport = .{
        .prefill = .{ &.{ 10, 90, 100, 110 }, &.{ 5, 45, 50, 55 } },
        .decode = .{ &.{ 1, 9, 10, 11 }, &.{ 2, 4, 5, 6 } },
        .conditions_arm = 1,
        .conditions_round = 2,
        .conditions = .{ .samples = 40, .swap_samples = 40, .swapped_out = true },
    };
    defer fake.deinit();

    const result = try execute(testing.allocator, arena.allocator(), testPlan(.{ .reps = 3 }), fake.transport(), null);
    try testing.expect(result.arms[1].complete);
    try testing.expectEqual(result_mod.Failure.none, result.arms[1].repetitions[2].failure);
}

test "each condition that voids a run is named, and a clean run has none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(?[]const u8, null), try conditionsReason(a, .{ .samples = 1 }));
    // Clean, with the soft limit already hit some time before the run.
    try testing.expectEqual(@as(?[]const u8, null), try conditionsReason(a, .{
        .samples = 10,
        .firmware_samples = 10,
        .firmware_since_boot_before = 0x8,
        .firmware_since_boot_after = 0x8,
    }));
    // Under-voltage came and went between samples: only "since boot"
    // shows it, and it is named once, not again as "now".
    try testing.expectEqualStrings("firmware reported between samples under-voltage", (try conditionsReason(a, .{
        .samples = 10,
        .firmware_samples = 10,
        .firmware_since_boot_before = 0x8,
        .firmware_since_boot_after = 0x9,
    })).?);
    try testing.expectEqualStrings(
        "firmware reported ARM frequency capped, soft temperature limit; pages swapped out",
        (try conditionsReason(a, .{
            .samples = 10,
            .firmware_samples = 10,
            .firmware_now = proto.firmware_arm_capped | proto.firmware_soft_temp_limit,
            .firmware_since_boot_before = 0,
            .firmware_since_boot_after = 0xa,
            .swap_samples = 10,
            .swapped_out = true,
        })).?,
    );
    // Pages coming back in, alone, are recorded and void nothing.
    try testing.expectEqual(@as(?[]const u8, null), try conditionsReason(a, .{ .samples = 10, .swap_samples = 10, .swapped_in = true }));
    const unknown = (try conditionsReason(a, .{ .samples = 10, .firmware_unreadable = true })).?;
    try testing.expect(std.mem.indexOf(u8, unknown, "video group") != null);
    try testing.expectEqualStrings(
        "throttle state unknown: a firmware read failed",
        (try conditionsReason(a, .{ .samples = 10, .firmware_samples = 9, .firmware_read_failed = true })).?,
    );
    // No frame while it ran. What the last one before it showed still counts.
    const none = "device state unknown: the probe sent no telemetry while it ran";
    try testing.expectEqualStrings(none, (try conditionsReason(a, .{})).?);
    try testing.expectEqualStrings(
        "firmware reported throttled; " ++ none,
        (try conditionsReason(a, .{ .firmware_now = proto.firmware_throttled })).?,
    );
}

test "stat best takes the fastest repetition, mean takes all of them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeTransport = .{
        .prefill = .{ &.{ 10, 90, 100, 110 }, &.{ 5, 45, 50, 55 } },
        .decode = .{ &.{ 1, 9, 10, 11 }, &.{ 2, 4, 5, 6 } },
    };
    defer fake.deinit();

    const result = try execute(
        testing.allocator,
        arena.allocator(),
        testPlan(.{ .reps = 3, .warmup = true, .stat = .best }),
        fake.transport(),
        null,
    );
    try testing.expectEqual(@as(?f64, 110), result.arms[0].metrics.get(.prefill).tps);
    try testing.expectEqual(@as(?f64, 11), result.arms[0].metrics.get(.decode).tps);
}

test "result json names the statistic and keeps every repetition" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeTransport = .{
        .prefill = .{ &.{ 10, 90, 100, 110 }, &.{ 5, 45, 50, 55 } },
        .decode = .{ &.{ 1, 9, 10, 11 }, &.{ 2, 4, 5, 6 } },
    };
    defer fake.deinit();

    const result = try execute(
        testing.allocator,
        arena.allocator(),
        testPlan(.{ .reps = 3, .warmup = true, .stat = .mean }),
        fake.transport(),
        null,
    );

    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    try json_mod.writeResult(&output.writer, result);
    const text = output.written();

    try testing.expect(std.mem.indexOf(u8, text, "\"stat\": \"mean\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"baseline\": \"zzz\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"decode_ratio_reason\": \"unverified workload or timing\"") != null);
    // The warm-up is present and labelled, not silently dropped.
    try testing.expect(std.mem.indexOf(u8, text, "\"measured\": false") != null);
}

test "a decode-only JSON measurement survives without a verified workload" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Arm 0 reports decode only and leaves prefill at zero.
    var fake: FakeTransport = .{
        .prefill = .{ &.{ 0, 0, 0, 0 }, &.{ 5, 45, 50, 55 } },
        .decode = .{ &.{ 1, 9, 10, 11 }, &.{ 2, 4, 5, 6 } },
        .omit_prefill_arm = 0,
    };
    defer fake.deinit();

    const result = try execute(
        testing.allocator,
        arena.allocator(),
        testPlan(.{ .reps = 3, .warmup = true, .stat = .mean }),
        fake.transport(),
        null,
    );

    try testing.expect(result.arms[0].complete);
    try testing.expectEqual(@as(?f64, null), result.arms[0].metrics.get(.prefill).tps);
    try testing.expectEqual(@as(?f64, 10), result.arms[0].metrics.get(.decode).tps);
    // Both raw metrics remain available.
    try testing.expectEqual(@as(?f64, 50), result.arms[1].metrics.get(.prefill).tps);
    try testing.expectEqual(@as(?f64, null), result.arms[1].metrics.get(.prefill).ratio);
    try testing.expectEqual(@as(?f64, null), result.arms[1].metrics.get(.decode).ratio);
}

test "a stopped run leaves holes, not a shorter sample" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeTransport = .{
        .prefill = .{ &.{ 10, 90, 100, 110 }, &.{ 5, 45, 50, 55 } },
        .decode = .{ &.{ 1, 9, 10, 11 }, &.{ 2, 4, 5, 6 } },
    };
    defer fake.deinit();

    // Stop after the warm-up and the first measured round.
    var stopper: Stopper = .{ .after = 4 };
    const result = try execute(
        testing.allocator,
        arena.allocator(),
        testPlan(.{ .reps = 3, .warmup = true, .stat = .mean }),
        fake.transport(),
        stopper.recorder(),
    );

    try testing.expectEqual(@as(usize, 4), fake.order.items.len);
    for (result.arms) |arm| {
        try testing.expect(!arm.complete);
        try testing.expectEqual(@as(?f64, null), arm.metrics.get(.decode).tps);
        try testing.expectEqual(result_mod.Failure.not_run, arm.repetitions[2].failure);
        try testing.expectEqualStrings("not run", arm.repetitions[2].reason);
        try testing.expectEqual(@as(u8, 3), arm.repetitions[3].round);
    }
}

/// Stops the run once `after` invocations have started.
const Stopper = struct {
    after: usize,
    started_count: usize = 0,

    fn recorder(self: *Stopper) Recorder {
        return .{ .context = self, .started = started, .stop_requested = stopRequested };
    }

    fn started(context: *anyopaque, _: Invocation) void {
        const self: *Stopper = @ptrCast(@alignCast(context));
        self.started_count += 1;
    }

    fn stopRequested(context: *anyopaque) bool {
        const self: *Stopper = @ptrCast(@alignCast(context));
        return self.started_count >= self.after;
    }
};

test "a streaming adapter's progress reaches the recorder" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var watcher: ProgressWatcher = .{};
    var fake: FakeTransport = .{
        .prefill = .{ &.{ 10, 90 }, &.{ 5, 45 } },
        .decode = .{ &.{ 1, 9 }, &.{ 2, 4 } },
        .stream_binary_arm = 0,
    };
    defer fake.deinit();

    // Arm 0 is the streaming adapter here, so its parser has to be the
    // one that reads frames.
    var plan = testPlan(.{ .n_generate = 2, .reps = 1, .warmup = false, .stat = .mean });
    var arms = [_]plan_mod.ArmPlan{ plan.arms[0], plan.arms[1] };
    arms[0].parser = .zzz_binary;
    plan.arms = &arms;

    _ = try execute(testing.allocator, arena.allocator(), plan, fake.transport(), watcher.recorder());

    // One update per distinct report, and none from the summary arm.
    try testing.expectEqual(@as(usize, 2), watcher.updates);
    try testing.expectEqual(@as(u8, 2), watcher.last.phase);
    try testing.expectEqual(@as(f64, 9), watcher.last.decode_tps);
}

const ProgressWatcher = struct {
    updates: usize = 0,
    last: engine_parser.Progress = .{ .phase = 255 },

    fn recorder(self: *ProgressWatcher) Recorder {
        return .{ .context = self, .progress = progress };
    }

    fn progress(context: *anyopaque, _: Invocation, update: engine_parser.Progress) void {
        const self: *ProgressWatcher = @ptrCast(@alignCast(context));
        self.updates += 1;
        self.last = update;
    }
};

// Inject output at the public coordinator's transport boundary.
const BinaryFixture = struct {
    binary: []const u8,
    extra: []const u8 = "",
    code: i32 = 0,
    rows: ?[]const u8 = null,

    fn send(ctx: *anyopaque, inv: Invocation, sink: exec_client.Sink) anyerror!exec_client.Outcome {
        const self: *BinaryFixture = @ptrCast(@alignCast(ctx));
        if (inv.arm == 0) {
            sink.write(sink.context, .stdout, self.binary);
            if (self.extra.len != 0) sink.write(sink.context, .stdout, self.extra);
        } else sink.write(sink.context, .stdout, self.rows.?);
        return .{ .kind = .exited, .reason = .none, .exit_code = self.code };
    }

    fn run(self: *BinaryFixture, a: std.mem.Allocator) !result_mod.Result {
        var plan = testPlan(.{ .n_prompt = 128, .n_generate = 32, .reps = 1, .warmup = false });
        var arms = [_]plan_mod.ArmPlan{ plan.arms[0], plan.arms[1] };
        arms[0].parser = .zzz_binary;
        plan.arms = arms[0..1];
        return execute(testing.allocator, a, plan, .{ .context = self, .execute = send }, null);
    }

    const done: proto.EngineReport = .{ .phase = 2, .ts_ns = std.time.ns_per_s, .token_index = 32, .tokens_total = 32, .decode_tok_s = 32, .prefill_tok_s = 128 };
};

test "binary comparison rejects EOF with an incomplete report after phase 2" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const report: proto.EngineReport = .{ .phase = 2, .ts_ns = 4 * std.time.ns_per_s, .token_index = 32, .tokens_total = 32, .decode_tok_s = 8, .prefill_tok_s = 0 };
    const bytes = std.mem.asBytes(&report);
    var fixture: BinaryFixture = .{ .binary = bytes[0..13] };
    const partial = (try fixture.run(a)).arms[0];
    try testing.expectEqual(result_mod.Failure.no_result, partial.repetitions[0].failure);
    fixture.binary = bytes;
    fixture.extra = bytes[0..13];
    const run = try fixture.run(a);
    const result = run.arms[0];
    try testing.expect(!result.repetitions[0].valid());
    var json: std.Io.Writer.Allocating = .init(a);
    try json_mod.writeResult(&json.writer, run);
    try testing.expect(std.mem.indexOf(u8, json.written(), "\"complete\": false") != null);
    try testing.expect(std.mem.indexOf(u8, json.written(), "\"failure\": \"no_result\"") != null);
    try testing.expect(!result.complete and result.metrics.get(.decode).tps == null and result.metrics.get(.prefill).tps == null and result.metrics.get(.decode).ratio == null);
}

test "binary comparison rejects zero of 32 generated tokens" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const report: proto.EngineReport = .{ .phase = 2, .ts_ns = 1, .token_index = 0, .tokens_total = 32, .decode_tok_s = 42, .prefill_tok_s = 128 };
    var fixture: BinaryFixture = .{ .binary = std.mem.asBytes(&report) };
    const result = (try fixture.run(arena.allocator())).arms[0];
    try testing.expect(!result.complete and result.metrics.get(.decode).tps == null and result.metrics.get(.prefill).tps == null and result.metrics.get(.decode).ratio == null);
}

test "binary comparison rejects terminal then exit 7 (control)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fixture: BinaryFixture = .{ .binary = std.mem.asBytes(&BinaryFixture.done), .code = 7 };
    const result = (try fixture.run(arena.allocator())).arms[0];
    try testing.expectEqual(result_mod.Failure.nonzero_exit, result.repetitions[0].failure);
    try testing.expect(!result.complete and result.metrics.get(.decode).tps == null and result.metrics.get(.prefill).tps == null and result.metrics.get(.decode).ratio == null);
}

test "comparison retains unverified raw phases without a ratio" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var plan = testPlan(.{ .reps = 1, .warmup = false, .n_prompt = 128, .n_generate = 32, .threads = 6 });
    var arms = [_]plan_mod.ArmPlan{ plan.arms[0], plan.arms[1] };
    arms[0].parser = .zzz_binary;
    arms[0].profile = .zzz;
    arms[1].parser = .llama_bench_json;
    arms[1].profile = .llama_depth;
    plan.arms = &arms;
    const start =
        \\[{"n_gen":32,"n_prompt":0,"avg_ts":40,
    ;
    const matched = start ++ "\"n_depth\":128,\"n_threads\":6}]";
    var report = BinaryFixture.done;
    var fixture: BinaryFixture = .{ .binary = std.mem.asBytes(&report) };
    const transport: Transport = .{ .context = &fixture, .execute = BinaryFixture.send };
    for ([_][]const u8{
        start ++ "\"n_threads\":6}]",
        start ++ "\"n_depth\":0,\"n_threads\":6}]",
        start ++ "\"n_depth\":128,\"n_threads\":4}]",
        start ++ "\"n_depth\":128}]",
        start ++ "\"n_depth\":128,\"n_threads\":6,\"ts\":[39,41]}]",
        start ++ "\"n_depth\":128,\"n_threads\":6,\"n_gpu_layers\":1}]",
    }) |rows| {
        fixture.rows = rows;
        const arm = (try execute(testing.allocator, arena.allocator(), plan, transport, null)).arms[1];
        try testing.expectEqual(40, arm.metrics.get(.decode).tps.?);
        try testing.expect(arm.metrics.get(.decode).ratio == null and arm.metrics.get(.decode).ratio_reason != null);
    }

    fixture.rows = matched;
    report.token_index = 7;
    const early = try execute(testing.allocator, arena.allocator(), plan, transport, null);
    try testing.expectEqual(32, early.arms[0].metrics.get(.decode).tps.?);
    try testing.expect(early.arms[1].metrics.get(.decode).ratio == null);
    try testing.expectEqualStrings("early stop", early.arms[1].metrics.get(.decode).ratio_reason.?);

    report.token_index = 32;
    arms[1].profile = .unverified;
    arms[1].argv = &.{ "custom", "-d", "12" };
    fixture.rows =
        \\[{"n_gen":32,"n_prompt":0,"n_depth":12,"n_threads":6,"avg_ts":50},
        \\ {"n_gen":32,"n_prompt":0,"n_depth":128,"n_threads":6,"avg_ts":40}]
    ;
    const custom = (try execute(testing.allocator, arena.allocator(), plan, transport, null)).arms[1];
    try testing.expectEqual(50, custom.metrics.get(.decode).tps.?);
    try testing.expect(custom.metrics.get(.decode).ratio == null);
}

test "a repetition whose output did not arrive whole is void and says so in the receipt" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeTransport = .{
        .prefill = .{ &.{ 10, 90, 100, 110 }, &.{ 5, 45, 50, 55 } },
        .decode = .{ &.{ 1, 9, 10, 11 }, &.{ 2, 4, 5, 6 } },
        .gap_arm = 1,
        .gap_round = 2,
    };
    defer fake.deinit();

    const result = try execute(testing.allocator, arena.allocator(), testPlan(.{ .reps = 3 }), fake.transport(), null);
    try testing.expect(result.arms[0].complete);
    try testing.expect(!result.arms[1].complete);
    try testing.expectEqual(@as(?f64, null), result.arms[1].metrics.get(.decode).tps);
    // Unlike a run voided by its conditions, no number survives: it was
    // read from bytes the engine did not write in that order.
    try testing.expect(!result.arms[1].repetitions[2].sample.any());

    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    try json_mod.writeResult(&output.writer, result);
    try testing.expect(std.mem.indexOf(u8, output.written(), "\"failure\": \"incomplete_output\"") != null);
    try testing.expect(std.mem.indexOf(u8, output.written(), "\"reason\": \"output chunks missing, repeated or out of order\"") != null);
}

/// Fails the call numbered `fail_at`, from 0, and answers every other.
const FailingOnce = struct {
    err: anyerror,
    fail_at: usize,
    calls: usize = 0,
    finished_count: usize = 0,

    fn transport(self: *FailingOnce) Transport {
        return .{ .context = self, .execute = FailingOnce.execute };
    }

    fn recorder(self: *FailingOnce) Recorder {
        return .{ .context = self, .finished = finished };
    }

    fn execute(context: *anyopaque, _: Invocation, sink: exec_client.Sink) anyerror!exec_client.Outcome {
        const self: *FailingOnce = @ptrCast(@alignCast(context));
        defer self.calls += 1;
        if (self.calls == self.fail_at) return self.err;
        sink.write(sink.context, .stdout, "{\"prefill_tps\": 100, \"decode_tps\": 50}");
        return .{ .kind = .exited, .reason = .none };
    }

    fn finished(context: *anyopaque, _: Invocation, _: result_mod.Repetition) void {
        const self: *FailingOnce = @ptrCast(@alignCast(context));
        self.finished_count += 1;
    }
};

test "after the probe is lost no repetition waits for it, and the result says what lost it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const plan = testPlan(.{ .reps = 2, .warmup = true });
    // In the first run, in one between others, and in the last of the six.
    for ([_]anyerror{ error.ClientDeadline, error.ProbeGone, error.Desync }) |err| for ([_]usize{ 0, 3, 5 }) |fail_at| {
        errdefer std.debug.print("{t} in run {d}\n", .{ err, fail_at });
        var probe: FailingOnce = .{ .err = err, .fail_at = fail_at };
        const result = try execute(testing.allocator, arena.allocator(), plan, probe.transport(), probe.recorder());
        try testing.expectEqual(fail_at + 1, probe.calls);
        try testing.expectEqual(probe.calls, probe.finished_count);
        var counts: std.EnumArray(result_mod.Failure, usize) = .initFill(0);
        for (result.arms) |arm| {
            try testing.expect(!arm.complete or fail_at == 5);
            for (arm.repetitions) |repetition| {
                counts.getPtr(repetition.failure).* += 1;
                switch (repetition.failure) {
                    .transport => try testing.expectEqualStrings(@errorName(err), repetition.reason),
                    .not_run => try testing.expectEqualStrings("not run", repetition.reason),
                    else => try testing.expect(repetition.valid()),
                }
            }
        }
        try testing.expectEqual(1, counts.get(.transport));
        try testing.expectEqual(5 - fail_at, counts.get(.not_run));

        var output: std.Io.Writer.Allocating = .init(arena.allocator());
        try json_mod.writeResult(&output.writer, result);
        const reason = try std.fmt.allocPrint(arena.allocator(), "\"failure\": \"transport\",\n          \"reason\": \"{t}\"", .{err});
        try testing.expectEqual(1, std.mem.count(u8, output.written(), reason));
        try testing.expectEqual(5 - fail_at, std.mem.count(u8, output.written(), "\"failure\": \"not_run\""));
    };
}

test "a request too large for the probe costs its own repetition and no other" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var probe: FailingOnce = .{ .err = error.RequestTooLarge, .fail_at = 2 };
    const result = try execute(testing.allocator, arena.allocator(), testPlan(.{ .reps = 2, .warmup = true }), probe.transport(), null);
    try testing.expectEqual(6, probe.calls);
    try testing.expectEqual(result_mod.Failure.transport, result.arms[0].repetitions[1].failure);
    try testing.expectEqualStrings("RequestTooLarge", result.arms[0].repetitions[1].reason);
    try testing.expect(result.arms[0].repetitions[2].valid());
    try testing.expect(result.arms[1].complete);
}

test "running out of memory ends the comparison without a result, and a lost probe with one" {
    const Broken = struct {
        fn execute(context: *anyopaque, _: Invocation, _: exec_client.Sink) anyerror!exec_client.Outcome {
            const err: *const anyerror = @ptrCast(@alignCast(context));
            return err.*;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const plan = testPlan(.{ .reps = 1, .warmup = false });
    var err: anyerror = error.OutOfMemory;
    const transport: Transport = .{ .context = @ptrCast(&err), .execute = Broken.execute };
    try testing.expectError(error.OutOfMemory, execute(testing.allocator, arena.allocator(), plan, transport, null));
    err = error.ProbeGone;
    const lost = try execute(testing.allocator, arena.allocator(), plan, transport, null);
    try testing.expectEqual(result_mod.Failure.transport, lost.arms[0].repetitions[0].failure);
}

/// Both arms of one round, the second on a device that throttled.
fn compareOnce(gpa: std.mem.Allocator, arena: std.mem.Allocator) !void {
    var fake: FakeTransport = .{
        .prefill = .{ &.{ 0, 90 }, &.{ 0, 45 } },
        .decode = .{ &.{ 0, 9 }, &.{ 0, 4 } },
        .conditions_arm = 1,
        .conditions_round = 1,
        .conditions = .{ .samples = 40, .firmware_samples = 40, .firmware_now = proto.firmware_soft_temp_limit },
    };
    defer fake.deinit();
    var plan = testPlan(.{ .reps = 1, .warmup = false });
    plan.conditions = .linux;
    const result = try execute(gpa, arena, plan, fake.transport(), null);
    try testing.expectEqual(result_mod.Failure.none, result.arms[0].repetitions[0].failure);
    try testing.expectEqual(result_mod.Failure.conditions, result.arms[1].repetitions[0].failure);
}

fn compareOnceInArena(arena: std.mem.Allocator) !void {
    return compareOnce(arena, arena);
}

test "running out of memory is never recorded as an engine's failure" {
    const failing_allocator = @import("../failing_allocator.zig");
    try failing_allocator.checkEachInArena(compareOnceInArena, .{});
    // What came from `gpa` is given back wherever the comparison ends.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try failing_allocator.checkEach(compareOnce, .{arena.allocator()});
}

/// The final report of a streaming run that generated 32 tokens.
fn finalReport(prefill_tps: f32, decode_tps: f32) proto.EngineReport {
    return .{
        .phase = 2,
        .ts_ns = 1,
        .token_index = 32,
        .tokens_total = 32,
        .prefill_tok_s = prefill_tps,
        .decode_tok_s = decode_tps,
    };
}

/// A JSON summary that fills `out`: two rates, then a log.
fn longSummary(out: []u8, prefill_tps: f32, decode_tps: f32) !void {
    const head = try std.fmt.bufPrint(out, "{{\"prefill_tps\": {d}, \"decode_tps\": {d}, \"log\": \"", .{ prefill_tps, decode_tps });
    const tail = "\"}";
    @memset(out[head.len..], 'x');
    @memcpy(out[out.len - tail.len ..], tail);
}

/// An arm whose output `parser` reads, for tests that run one engine.
fn testArm(parser: engine_manifest.Parser) plan_mod.ArmPlan {
    return .{
        .id = "fixture",
        .label = "fixture",
        .parser = parser,
        .fidelity = .summary,
        .metrics = .{ .prefill = "prefill_tps", .decode = "decode_tps" },
        .argv = &.{"fixture"},
    };
}

/// Every repetition of the largest comparison, at rates that follow from its
/// arm and round.
const LargestRun = struct {
    parser: engine_manifest.Parser,
    /// Counts what both of the comparison's allocators hold.
    memory: *const testing.FailingAllocator,
    summary: []u8,
    held_max_bytes: usize = 0,

    fn prefill(arm: usize, round: u8) f32 {
        return @floatFromInt(100 * (arm + 1) + round);
    }

    fn decode(arm: usize, round: u8) f32 {
        return @floatFromInt(10 * (arm + 1) + round);
    }

    fn send(context: *anyopaque, invocation: Invocation, sink: exec_client.Sink) anyerror!exec_client.Outcome {
        const self: *LargestRun = @ptrCast(@alignCast(context));
        self.held_max_bytes = @max(self.held_max_bytes, self.heldBytes());
        const prefill_tps = prefill(invocation.arm, invocation.round);
        const decode_tps = decode(invocation.arm, invocation.round);
        if (self.parser == .zzz_binary) {
            sink.write(sink.context, .stdout, std.mem.asBytes(&finalReport(prefill_tps, decode_tps)));
        } else {
            try longSummary(self.summary, prefill_tps, decode_tps);
            sink.write(sink.context, .stdout, self.summary);
        }
        return .{ .kind = .exited, .reason = .none };
    }

    fn heldBytes(self: *const LargestRun) usize {
        return self.memory.allocated_bytes - self.memory.freed_bytes;
    }
};

test "the largest comparison holds its results, not its output" {
    const summary = try testing.allocator.alloc(u8, parse_buffer_bytes);
    defer testing.allocator.free(summary);
    for ([_]engine_manifest.Parser{ .zzz_binary, .json_object }) |parser| {
        var memory: testing.FailingAllocator = .init(testing.allocator, .{});
        var arena: std.heap.ArenaAllocator = .init(memory.allocator());
        defer arena.deinit();
        var fixture: LargestRun = .{ .parser = parser, .memory = &memory, .summary = summary };
        var plan = testPlan(.{ .reps = plan_mod.reps_max, .warmup = true });
        plan.arms = &@as([plan_mod.arms_max]plan_mod.ArmPlan, @splat(testArm(parser)));

        const result = try execute(memory.allocator(), arena.allocator(), plan, .{ .context = &fixture, .execute = LargestRun.send }, null);

        // The 136 repetitions take 600 KiB. A parse buffer kept for each
        // would take 34 MiB.
        const limit_bytes = 2 * 1024 * 1024;
        try testing.expect(fixture.held_max_bytes <= limit_bytes);
        try testing.expect(fixture.heldBytes() <= limit_bytes);

        for (result.arms, 1..) |arm, position| {
            // Rounds 1 to 16 average 8.5; the warm-up is left out.
            const base: f64 = @floatFromInt(position);
            try testing.expectEqual(100 * base + 8.5, arm.metrics.get(.prefill).tps.?);
            try testing.expectEqual(10 * base + 8.5, arm.metrics.get(.decode).tps.?);
            try testing.expectEqual(17, arm.repetitions.len);
            for (arm.repetitions, 0..) |repetition, round| {
                try testing.expectEqual(result_mod.Failure.none, repetition.failure);
                try testing.expectEqual(round, repetition.round);
                try testing.expectEqual(LargestRun.prefill(position - 1, repetition.round), repetition.sample.prefill_tps.?);
                try testing.expectEqual(LargestRun.decode(position - 1, repetition.round), repetition.sample.decode_tps.?);
            }
        }
    }
}

/// Answers each repetition with the next of `runs`.
const Replay = struct {
    runs: []const Run,
    /// Written to each repetition's sink once the next one is running.
    late: []const u8 = "",
    next: usize = 0,
    last_sink: ?exec_client.Sink = null,

    const Run = struct {
        stdout: []const u8,
        telemetry: exec_client.Telemetry = .{},
        /// What the repetition must come to.
        failure: result_mod.Failure = .none,
        prefill_tps: ?f64 = null,
        decode_tps: ?f64 = null,
    };

    fn send(context: *anyopaque, _: Invocation, sink: exec_client.Sink) anyerror!exec_client.Outcome {
        const self: *Replay = @ptrCast(@alignCast(context));
        const run = self.runs[self.next];
        self.next += 1;
        self.writeLate();
        self.last_sink = sink;
        sink.write(sink.context, .stdout, run.stdout);
        return .{ .kind = .exited, .reason = .none, .telemetry = run.telemetry };
    }

    fn writeLate(self: *Replay) void {
        const sink = self.last_sink orelse return;
        if (self.late.len > 0) sink.write(sink.context, .stdout, self.late);
    }

    /// Runs one arm once per entry of `runs` and checks what each came to.
    fn check(self: *Replay, arena: std.mem.Allocator, parser: engine_manifest.Parser, recorder: ?Recorder) !void {
        var plan = testPlan(.{ .reps = @intCast(self.runs.len), .warmup = false });
        plan.arms = &.{testArm(parser)};
        const result = try execute(testing.allocator, arena, plan, .{ .context = self, .execute = send }, recorder);
        for (self.runs, result.arms[0].repetitions, 1..) |run, repetition, round| {
            errdefer std.debug.print("{s}, round {d}\n", .{ parser.label(), round });
            try testing.expectEqual(run.failure, repetition.failure);
            try testing.expectEqual(run.prefill_tps, repetition.sample.prefill_tps);
            try testing.expectEqual(run.decode_tps, repetition.sample.decode_tps);
        }
    }
};

test "no repetition reads what an earlier one printed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // One space past the limit: without it the document is whole.
    const oversized = try testing.allocator.alloc(u8, parse_buffer_bytes + 1);
    defer testing.allocator.free(oversized);
    try longSummary(oversized[0..parse_buffer_bytes], 80, 40);
    oversized[parse_buffer_bytes] = ' ';
    const summary = "{\"prefill_tps\": 100, \"decode_tps\": 50}";
    var json: Replay = .{
        .runs = &.{
            .{ .stdout = oversized[0..parse_buffer_bytes], .prefill_tps = 80, .decode_tps = 40 },
            .{ .stdout = summary, .prefill_tps = 100, .decode_tps = 50 },
            // The two bytes it lacks are where the last run left them.
            .{ .stdout = summary[0 .. summary.len - 2], .failure = .malformed },
            .{ .stdout = summary, .prefill_tps = 100, .decode_tps = 50 },
            .{ .stdout = "", .failure = .malformed },
            .{ .stdout = oversized, .failure = .output_too_large },
            .{ .stdout = "{\"decode_tps\": 7}", .decode_tps = 7 },
        },
    };
    try json.check(arena.allocator(), .json_object, null);

    const report = std.mem.asBytes(&finalReport(100, 50));
    const text: proto.TokenText = .{ .seq = 0, .byte_len = 0, .flags = proto.TokenText.flag_final };
    const long = std.mem.asBytes(&text).* ++ std.mem.asBytes(&text).* ++ std.mem.asBytes(&finalReport(80, 40)).*;
    var binary: Replay = .{ .runs = &.{
        .{ .stdout = &long, .prefill_tps = 80, .decode_tps = 40 },
        .{ .stdout = report, .prefill_tps = 100, .decode_tps = 50 },
        .{ .stdout = report[0 .. report.len - 1], .failure = .no_result },
        .{ .stdout = report, .prefill_tps = 100, .decode_tps = 50 },
        .{ .stdout = "", .failure = .no_result },
        .{ .stdout = "decode 50 tok/s\n", .failure = .malformed },
        .{ .stdout = report, .prefill_tps = 100, .decode_tps = 50 },
    } };
    try binary.check(arena.allocator(), .zzz_binary, null);
}

test "output that arrives after its repetition is over is dropped" {
    const Tally = struct {
        bytes: usize = 0,

        fn output(context: *anyopaque, _: Invocation, _: proto.RawOutput.Stream, bytes: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.bytes += bytes.len;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const report = std.mem.asBytes(&finalReport(100, 50));
    const summary = "{\"prefill_tps\": 100, \"decode_tps\": 50}";
    for ([_]engine_manifest.Parser{ .zzz_binary, .json_object }, [_][]const u8{ report, summary }) |parser, output| {
        var tally: Tally = .{};
        const recorder: Recorder = .{ .context = &tally, .output = Tally.output };
        const run: Replay.Run = .{ .stdout = output, .prefill_tps = 100, .decode_tps = 50 };
        var replay: Replay = .{ .runs = &.{ run, run, run }, .late = output };
        try replay.check(arena.allocator(), parser, recorder);
        // The same once the whole comparison is over.
        replay.writeLate();
        try testing.expectEqual(3 * output.len, tally.bytes);
    }
}

test "a result holds no memory that running used, and its JSON is exact" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var replay: Replay = .{ .runs = &.{
        .{ .stdout = std.mem.asBytes(&finalReport(100, 20)), .telemetry = .{ .samples = 20 } },
        .{
            .stdout = "{\"prefill_tps\": \"50.5\", \"decode_tps\": 10}",
            .telemetry = .{ .samples = 20, .swap_samples = 20, .swapped_out = true },
        },
    } };
    var plan = testPlan(.{ .reps = 1, .warmup = false });
    var arms = [_]plan_mod.ArmPlan{ plan.arms[0], plan.arms[1] };
    arms[0].parser = .zzz_binary;
    arms[0].profile = .zzz;
    plan.arms = &arms;
    plan.conditions = .linux;

    // Written over before the result is read, so a slice into it would show.
    const working = try testing.allocator.alloc(u8, 2 * parse_buffer_bytes);
    defer testing.allocator.free(working);
    var gpa: std.heap.FixedBufferAllocator = .init(working);
    const result = try execute(gpa.allocator(), arena.allocator(), plan, .{ .context = &replay, .execute = Replay.send }, null);
    @memset(working, 'x');

    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    try json_mod.writeResult(&output.writer, result);
    try testing.expectEqualStrings(@embedFile("../testdata/comparison-result.json"), output.written());
}
