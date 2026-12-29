//! The comparison coordinator: what actually makes two engines'
//! numbers comparable.
//!
//! Everything that decides fairness lives here, not in the adapters. An
//! adapter declares what its tool *can* do; the run policy — how many
//! repetitions, which statistic, what order — is applied identically to
//! every engine in the comparison. A manifest cannot ask for three
//! repetitions of itself and one of its rival.
//!
//! Three rules the rest of the tool is built around:
//!
//! 1. **One warm-up per engine, excluded.** The first run of anything on
//!    a phone pays for page cache and clock ramp.
//! 2. **Round-major rotating order.** Engines alternate within a round so
//!    a device that ratchets down across a session drags both arms
//!    together instead of the one that always ran last.
//! 3. **No ratio from a partial sample.** A failed repetition leaves the
//!    other arms running for diagnosis, but the arm it belonged to
//!    publishes no aggregate. A smaller accidental sample is how a
//!    published number becomes irreproducible.

const std = @import("std");
const engine = @import("engine.zig");
pub const measurement_stats = @import("measurement_stats.zig");
const tui = @import("tuiz");
const manifest_mod = @import("engine_manifest.zig");
const parser_mod = @import("engine_parser.zig");
const exec_client = @import("exec_client.zig");
const proto = @import("proto");

pub const Stat = enum {
    mean,
    best,

    pub fn label(self: Stat) []const u8 {
        return @tagName(self);
    }

    pub fn parse(text: []const u8) ?Stat {
        return std.meta.stringToEnum(Stat, text);
    }
};

pub const reps_max: u8 = 16;
pub const arms_max: usize = 8;
/// Enough for a summary adapter's whole output; the streaming parser
/// only ever needs one frame of it.
pub const parse_buffer_bytes: usize = 256 * 1024;

pub const Policy = struct {
    reps: u8 = 3,
    warmup: bool = true,
    stat: Stat = .mean,
    threads: u32 = 4,
    n_prompt: u32 = 128,
    n_generate: u32 = 32,
    /// Enforced on the device, per repetition.
    timeout_ms: u32 = 300_000,
};

/// Only the built-in synthetic invocations have known phase boundaries
/// and execution settings. Overrides can reuse an id or output format.
pub const Profile = enum { unverified, zzz, llama_empty, llama_depth };

pub const ArmPlan = struct {
    profile: Profile = .unverified,
    id: []const u8,
    label: []const u8,
    parser: manifest_mod.Parser,
    fidelity: manifest_mod.Fidelity,
    metrics: manifest_mod.Metrics = .{},
    argv: []const []const u8,
    /// `KEY=VALUE` entries, already in the shape the wire carries.
    environment: []const []const u8 = &.{},
    /// Digest of the executable `argv[0]` selected, when the host can
    /// read it. Empty for a device-side binary this host cannot hash —
    /// recorded as empty rather than as the digest of something else.
    binary_sha256: []const u8 = "",
};

pub const Plan = struct {
    run_id: u64,
    device: []const u8,
    model_path: []const u8,
    model_sha256: []const u8 = "",
    policy: Policy,
    conditions: Conditions = .unjudged,
    /// `arms[0]` is the baseline every ratio is taken against.
    arms: []const ArmPlan,
};

/// Which device conditions void a repetition.
pub const Conditions = enum {
    /// None. Android keeps its long-standing behaviour: its probe reports
    /// no throttle state, and swapping there is routine.
    unjudged,
    /// A Linux device, judged on what its probe sees: the firmware's
    /// throttle bits where it can read them (a Raspberry Pi), and swap.
    linux,

    pub fn label(self: Conditions) []const u8 {
        return @tagName(self);
    }
};

/// Why a repetition is not a sample. The tag names are the `failure`
/// values in `result.json`, so stored receipts depend on them.
pub const Failure = enum {
    none,
    /// The operator stopped the run before this repetition happened. It
    /// is a hole in the sample, which is why it is a failure and not an
    /// absence: the arm publishes no aggregate either way.
    not_run,
    rejected,
    /// The run finished, but the device was in no state to measure:
    /// throttled, swapping, or with a throttle state it would not show.
    /// `reason` names each condition; the numbers stay in the receipt.
    conditions,
    timeout,
    cancelled,
    nonzero_exit,
    no_result,
    malformed,
    /// A chunk of the output went missing, came twice or came out of
    /// order. What is left can still parse, into a number the engine
    /// never printed, so none is recorded.
    incomplete_output,
    output_too_large,
    transport,

    pub fn label(self: Failure) []const u8 {
        return @tagName(self);
    }
};

pub const Repetition = struct {
    metrics: ?proto.ExecMetrics = null,
    /// 0 is the warm-up, which is run and recorded but never aggregated.
    round: u8,
    measured: bool,
    sample: parser_mod.Sample = .{},
    failure: Failure = .none,
    /// Probe-side reason, kept verbatim so a receipt says `disabled`
    /// rather than "it did not work".
    reason: []const u8 = "none",
    exit_code: i32 = 0,
    elapsed_ns: u64 = 0,
    stdout_bytes: u64 = 0,
    stderr_bytes: u64 = 0,
    /// Device conditions while this repetition ran. Two arms that
    /// rotated across a thermal ramp are only comparable if the receipt
    /// can show the ramp.
    telemetry: exec_client.Telemetry = .{},

    pub fn valid(self: Repetition) bool {
        return self.failure == .none and self.sample.any();
    }
};

pub const ArmResult = struct {
    id: []const u8,
    label: []const u8,
    fidelity: manifest_mod.Fidelity,
    repetitions: []Repetition,
    prefill_tps: ?f64 = null,
    decode_tps: ?f64 = null,
    prefill_ratio: ?f64 = null,
    decode_ratio: ?f64 = null,
    prefill_ratio_reason: ?[]const u8 = null,
    decode_ratio_reason: ?[]const u8 = null,
    prefill_stats: ?measurement_stats.Summary = null,
    decode_stats: ?measurement_stats.Summary = null,
    /// Every measured repetition produced a sample. A metric is
    /// aggregated only if every one of them also carried *that* metric,
    /// which is why an arm can be complete with a decode number and no
    /// prefill number.
    complete: bool = false,
};

pub const Result = struct {
    run_id: u64,
    device: []const u8,
    model_path: []const u8,
    model_sha256: []const u8,
    policy: Policy,
    conditions: Conditions = .unjudged,
    arms: []ArmResult,

    pub fn baseline(self: *const Result) *const ArmResult {
        return &self.arms[0];
    }
};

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

/// How a repetition actually gets run. Injected so the fairness rules
/// above are testable without a device: the coordinator is the part
/// that has to be right, and it never talks to a socket itself.
///
/// A repetition is over when `execute` returns. Its sink can still be called,
/// from the same thread, while the comparison's arena lives; the bytes are
/// dropped.
pub const Transport = struct {
    context: *anyopaque,
    execute: *const fn (
        context: *anyopaque,
        invocation: Invocation,
        sink: exec_client.Sink,
    ) anyerror!exec_client.Outcome,
};

/// Watches the run without changing it: the audit receipt writes the
/// raw bytes to disk through this, and a UI renders progress through the
/// same three calls. Nothing here can fail the run — a receipt that
/// cannot be written is reported at the end, not by aborting a
/// measurement halfway.
pub const Recorder = struct {
    context: *anyopaque,
    started: *const fn (context: *anyopaque, invocation: Invocation) void = noopStarted,
    output: *const fn (
        context: *anyopaque,
        invocation: Invocation,
        stream: proto.RawOutput.Stream,
        bytes: []const u8,
    ) void = noopOutput,
    finished: *const fn (context: *anyopaque, invocation: Invocation, repetition: Repetition) void = noopFinished,
    /// Mid-run signal from a streaming adapter, so a UI can render a run
    /// that has not finished. Summary adapters never produce one.
    progress: *const fn (context: *anyopaque, invocation: Invocation, update: parser_mod.Progress) void = noopProgress,
    /// Asked before each repetition. Stopping leaves the repetitions
    /// that did not happen marked `not_run`, so the arm publishes no
    /// aggregate rather than a shorter one.
    stopRequested: *const fn (context: *anyopaque) bool = noopStop,

    fn noopStarted(_: *anyopaque, _: Invocation) void {}
    fn noopProgress(_: *anyopaque, _: Invocation, _: parser_mod.Progress) void {}
    fn noopStop(_: *anyopaque) bool {
        return false;
    }
    fn noopOutput(_: *anyopaque, _: Invocation, _: proto.RawOutput.Stream, _: []const u8) void {}
    fn noopFinished(_: *anyopaque, _: Invocation, _: Repetition) void {}
};

/// Which arm runs in `slot` of `round`. Round 0 (the warm-up) and every
/// odd round keep the declared order; each later round rotates by one,
/// so no engine is permanently first.
pub fn armForSlot(arm_count: usize, round: u8, slot: usize) usize {
    std.debug.assert(arm_count > 0);
    const rotation: usize = if (round == 0) 0 else (round - 1) % arm_count;
    return (slot + rotation) % arm_count;
}

/// Run every repetition of `plan`, in order, on the calling thread.
///
/// The result is allocated in `arena` and borrows its names from `plan`.
/// `gpa` holds what only running needs, and gets all of it back before this
/// returns, whether with a result or an error.
pub fn execute(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    plan: Plan,
    transport: Transport,
    recorder: ?Recorder,
) !Result {
    if (plan.arms.len == 0) return error.NoArms;
    if (plan.arms.len > arms_max) return error.TooManyArms;
    if (plan.policy.reps == 0 or plan.policy.reps > reps_max) return error.BadRepetitionCount;

    const first_round: u8 = if (plan.policy.warmup) 0 else 1;
    var arms = try arena.alloc(ArmResult, plan.arms.len);
    for (plan.arms, 0..) |arm, index| {
        const count = plan.policy.reps + @as(usize, if (plan.policy.warmup) 1 else 0);
        const repetitions = try arena.alloc(Repetition, count);
        // Pre-filled rather than left undefined: a run stopped part way
        // still has to serialize, and every slot it never reached must
        // say so instead of reading as whatever was on the heap.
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
            const index = armForSlot(plan.arms.len, round, slot);
            const arm = plan.arms[index];
            const invocation: Invocation = .{
                .arm = index,
                .round = round,
                .argv = arm.argv,
                .environment = arm.environment,
                .timeout_ms = plan.policy.timeout_ms,
            };
            if (recorder) |watch| {
                if (watch.stopRequested(watch.context)) break :rounds;
                watch.started(watch.context, invocation);
            }
            const repetition = try runOnce(gpa, arena, parse_buffer, plan, arm, invocation, transport, recorder);
            arms[index].repetitions[written[index]] = repetition;
            written[index] += 1;
            if (recorder) |watch| watch.finished(watch.context, invocation, repetition);
        }
    }

    for (arms, plan.arms) |*arm, adapter| aggregate(arm, plan.policy, adapter.profile);
    applyRatios(arms);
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
    plan: Plan,
    arm: ArmPlan,
    invocation: Invocation,
    transport: Transport,
    recorder: ?Recorder,
) !Repetition {
    var parser: parser_mod.Parser = .init(arm.parser, arm.metrics, .{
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
        // The run never reached a verdict: the probe went away, or the
        // client's ceiling fired. Not a measurement, and not the
        // engine's fault — recorded as its own kind of failure.
        else => return .{
            .round = invocation.round,
            .measured = invocation.round > 0,
            .failure = .transport,
            .reason = "transport",
        },
    };

    var repetition: Repetition = .{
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
///   read of it failed, because unknown is never clean.
pub fn conditionsReason(arena: std.mem.Allocator, seen: exec_client.Telemetry) error{OutOfMemory}!?[]const u8 {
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

/// Fans one run's bytes out to the parser and the recorder. stdout is
/// parsed; stderr is only recorded, because engines print progress there
/// and a number lifted out of a progress line is not the number the tool
/// reported. Both streams reach the receipt verbatim.
const ParserSink = struct {
    /// Null once the repetition is over. Whatever arrives then belongs to no
    /// repetition: the parse buffer is the next one's.
    parser: ?*parser_mod.Parser,
    recorder: ?Recorder,
    invocation: Invocation,
    last_progress: ?parser_mod.Progress = null,

    fn sink(self: *ParserSink) exec_client.Sink {
        return .{ .context = self, .write = write };
    }

    fn write(context: *anyopaque, stream: proto.RawOutput.Stream, bytes: []const u8) void {
        const self: *ParserSink = @ptrCast(@alignCast(context));
        const parser = self.parser orelse return;
        if (stream == .stdout) parser.push(bytes);
        if (self.recorder) |watch| {
            watch.output(watch.context, self.invocation, stream, bytes);
            // Streaming adapters advance `latest` as frames arrive; a
            // summary adapter leaves it null and the UI says so rather
            // than animating a number it does not have.
            if (parser.latest) |update| {
                if (!std.meta.eql(self.last_progress, update)) {
                    self.last_progress = update;
                    watch.progress(watch.context, self.invocation, update);
                }
            }
        }
    }
};

fn requestedDepth(arm: ArmPlan, policy: Policy) ?u32 {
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

fn aggregate(arm: *ArmResult, policy: Policy, profile: Profile) void {
    var prefill: [reps_max]f64 = undefined;
    var decode: [reps_max]f64 = undefined;
    var prefill_count: usize = 0;
    var decode_count: usize = 0;
    var prefill_work: ?parser_mod.Work = null;
    var decode_work: ?parser_mod.Work = null;
    var valid: usize = 0;
    var measured: usize = 0;
    for (arm.repetitions) |repetition| {
        if (!repetition.measured) continue;
        measured += 1;
        if (!repetition.valid()) continue;
        valid += 1;
        const sample = repetition.sample;
        if (sample.prefill_work.ambiguous) arm.prefill_ratio_reason = "ambiguous rows";
        if (sample.decode_work.ambiguous) arm.decode_ratio_reason = "ambiguous rows";
        if (sample.prefill_tps) |value| {
            if (prefill_work != null and !std.meta.eql(prefill_work.?, sample.prefill_work))
                arm.prefill_ratio_reason = "work changed between repetitions";
            prefill_work = sample.prefill_work;
            prefill[prefill_count] = value;
            prefill_count += 1;
        }
        if (sample.decode_tps) |value| {
            if (decode_work != null and !std.meta.eql(decode_work.?, sample.decode_work))
                arm.decode_ratio_reason = "work changed between repetitions";
            decode_work = sample.decode_work;
            decode[decode_count] = value;
            decode_count += 1;
        }
    }
    // Every measured repetition, or no aggregate at all.
    arm.complete = measured == policy.reps and valid == measured and valid > 0;
    if (!arm.complete) return;
    // Per metric, for the same reason: a mean over the repetitions that
    // happened to report prefill is a different measurement than the one
    // the policy asked for.
    if (prefill_count == valid and arm.prefill_ratio_reason == null) {
        arm.prefill_tps = combine(prefill[0..valid], policy.stat);
        arm.prefill_stats = measurement_stats.summarize(prefill[0..valid]);
        arm.prefill_ratio_reason = unverified(profile, policy, prefill_work.?, .prefill);
    }
    if (decode_count == valid and arm.decode_ratio_reason == null) {
        arm.decode_tps = combine(decode[0..valid], policy.stat);
        arm.decode_stats = measurement_stats.summarize(decode[0..valid]);
        arm.decode_ratio_reason = unverified(profile, policy, decode_work.?, .decode);
    }
}

/// Every sample's rate passed `engine.validTokS`, so none is past the f32
/// range and no sum of `reps_max` of them overflows.
fn combine(values: []const f64, stat: Stat) f64 {
    switch (stat) {
        .mean => {
            var total: f64 = 0;
            for (values) |value| total += value;
            return total / @as(f64, @floatFromInt(values.len));
        },
        .best => {
            var best = values[0];
            for (values[1..]) |value| best = @max(best, value);
            return best;
        },
    }
}

/// Compare each phase to the same reference workload. Equal rates,
/// matching adapter names or a shared output schema prove nothing about
/// how much work was timed.
fn unverified(profile: Profile, policy: Policy, work: parser_mod.Work, phase: enum { prefill, decode }) ?[]const u8 {
    const depth = if (phase == .prefill) 0 else policy.n_prompt;
    switch (profile) {
        .unverified => return "unverified workload or timing",
        .zzz => {
            // The synthetic prompt length is fixed by the command.
            if (phase == .decode and work.tokens != policy.n_generate) return "early stop";
        },
        .llama_empty, .llama_depth => {
            const requested = if (profile == .llama_empty) 0 else policy.n_prompt;
            if (work.depth == null) return "missing starting depth";
            if (work.depth != requested or work.depth != depth) return "different starting depth";
            if (work.threads != policy.threads) return "different or missing thread count";
            if (work.gpu_layers) |layers| if (layers != 0) return "GPU offload requested";
            if (work.samples) |count| if (count != 1) return "different internal repetition count";
        },
    }
    return null;
}

fn applyRatios(arms: []ArmResult) void {
    const base = arms[0];
    for (arms) |*arm| {
        arm.prefill_ratio = ratio(arm.prefill_tps, base.prefill_tps, &arm.prefill_ratio_reason, base.prefill_ratio_reason);
        arm.decode_ratio = ratio(arm.decode_tps, base.decode_tps, &arm.decode_ratio_reason, base.decode_ratio_reason);
    }
}

fn ratio(value: ?f64, base: ?f64, reason: *?[]const u8, baseline_reason: ?[]const u8) ?f64 {
    const numerator = value orelse return null;
    if (reason.* != null) return null;
    if (baseline_reason != null or base == null) {
        reason.* = baseline_reason orelse "missing baseline";
        return null;
    }
    // Defensive: every recorded rate has passed this. Dividing by anything
    // else can give infinity or NaN, and JSON has neither.
    if (!engine.validTokS(base.?) or !engine.validTokS(numerator)) {
        reason.* = "rate out of range";
        return null;
    }
    return numerator / base.?;
}

/// The `result.json` schema, shared by the receipt on disk and by
/// `zzzbench compare --json`. One schema, so a scripted consumer and a
/// stored receipt never drift apart.
pub fn writeJson(writer: *std.Io.Writer, result: Result) !void {
    var json: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try json.objectField("run_id");
    try json.write(result.run_id);
    try json.objectField("device");
    try json.write(result.device);
    try json.objectField("model_path");
    try json.write(result.model_path);
    try json.objectField("model_sha256");
    try json.write(result.model_sha256);

    try json.objectField("policy");
    try json.beginObject();
    try json.objectField("reps");
    try json.write(result.policy.reps);
    try json.objectField("warmup");
    try json.write(result.policy.warmup);
    try json.objectField("stat");
    try json.write(result.policy.stat.label());
    try json.objectField("threads");
    try json.write(result.policy.threads);
    try json.objectField("n_prompt");
    try json.write(result.policy.n_prompt);
    try json.objectField("n_generate");
    try json.write(result.policy.n_generate);
    try json.objectField("timeout_ms");
    try json.write(result.policy.timeout_ms);
    try json.endObject();

    try json.objectField("conditions");
    try json.write(result.conditions.label());

    try json.objectField("baseline");
    try json.write(result.baseline().id);

    try json.objectField("engines");
    try json.beginArray();
    for (result.arms) |arm| {
        try json.beginObject();
        try json.objectField("id");
        try json.write(arm.id);
        try json.objectField("label");
        try json.write(arm.label);
        try json.objectField("fidelity");
        try json.write(@tagName(arm.fidelity));
        try json.objectField("complete");
        try json.write(arm.complete);
        try json.objectField("prefill_tps");
        try json.write(arm.prefill_tps);
        try json.objectField("decode_tps");
        try json.write(arm.decode_tps);
        try json.objectField("prefill_ratio");
        try json.write(arm.prefill_ratio);
        try json.objectField("decode_ratio");
        try json.write(arm.decode_ratio);
        try json.objectField("prefill_ratio_reason");
        try json.write(arm.prefill_ratio_reason);
        try json.objectField("decode_ratio_reason");
        try json.write(arm.decode_ratio_reason);
        try json.objectField("prefill_stats");
        try json.write(arm.prefill_stats);
        try json.objectField("decode_stats");
        try json.write(arm.decode_stats);
        try json.objectField("repetitions");
        try json.beginArray();
        for (arm.repetitions) |repetition| {
            try json.beginObject();
            try json.objectField("round");
            try json.write(repetition.round);
            try json.objectField("measured");
            try json.write(repetition.measured);
            try json.objectField("prefill_tps");
            try json.write(repetition.sample.prefill_tps);
            try json.objectField("decode_tps");
            try json.write(repetition.sample.decode_tps);
            try json.objectField("prefill_work");
            try json.write(repetition.sample.prefill_work);
            try json.objectField("decode_work");
            try json.write(repetition.sample.decode_work);
            try json.objectField("failure");
            try json.write(repetition.failure.label());
            try json.objectField("reason");
            try json.write(repetition.reason);
            try json.objectField("exit_code");
            try json.write(repetition.exit_code);
            try json.objectField("elapsed_ns");
            try json.write(repetition.elapsed_ns);
            try json.objectField("stdout_bytes");
            try json.write(repetition.stdout_bytes);
            try json.objectField("stderr_bytes");
            try json.write(repetition.stderr_bytes);
            try json.objectField("telemetry");
            try json.beginObject();
            try json.objectField("samples");
            try json.write(repetition.telemetry.samples);
            try json.objectField("soc_temp_mc");
            if (repetition.telemetry.sawSocTemp()) {
                try json.write([2]i32{
                    repetition.telemetry.soc_temp_mc_min,
                    repetition.telemetry.soc_temp_mc_max,
                });
            } else {
                // Not sampled is not zero — a probe with no readable
                // thermal zone must not read as a cold device.
                try json.write(null);
            }
            try json.objectField("power_mw");
            if (repetition.telemetry.sawPower()) {
                try json.write([2]u32{
                    repetition.telemetry.power_mw_min,
                    repetition.telemetry.power_mw_max,
                });
            } else {
                try json.write(null);
            }
            try json.objectField("throttled");
            try json.write(repetition.telemetry.throttled);
            try writeFirmware(&json, repetition.telemetry);
            try json.objectField("swap");
            if (repetition.telemetry.swap_samples > 0) {
                try json.write(.{
                    .samples = repetition.telemetry.swap_samples,
                    .swapped_out = repetition.telemetry.swapped_out,
                    .swapped_in = repetition.telemetry.swapped_in,
                });
            } else try json.write(null);
            try json.endObject();
            try json.objectField("process_metrics");
            try writeProcessMetrics(&json, repetition.metrics);
            try json.endObject();
        }
        try json.endArray();
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try writer.writeByte('\n');
}

/// A Raspberry Pi firmware's view of the run, or null where no frame
/// carried one. Bits are `proto.firmware_*`, written as hex.
fn writeFirmware(json: *std.json.Stringify, seen: exec_client.Telemetry) !void {
    try json.objectField("firmware");
    if (seen.firmware_samples == 0 and !seen.firmware_unreadable and !seen.firmware_read_failed) return json.write(null);
    try json.beginObject();
    try json.objectField("samples");
    try json.write(seen.firmware_samples);
    try json.objectField("unreadable");
    try json.write(seen.firmware_unreadable);
    try json.objectField("read_failed");
    try json.write(seen.firmware_read_failed);
    var buf: [3][8]u8 = undefined;
    try json.objectField("throttle_now");
    try json.write(try std.fmt.bufPrint(&buf[0], "0x{x}", .{seen.firmware_now}));
    try json.objectField("since_boot");
    if (seen.firmware_since_boot_before) |before| {
        try json.write([2][]const u8{
            try std.fmt.bufPrint(&buf[1], "0x{x}", .{before}),
            try std.fmt.bufPrint(&buf[2], "0x{x}", .{seen.firmware_since_boot_after}),
        });
    } else try json.write(null);
    try json.objectField("arm_clock_mhz");
    if (seen.sawArmClock()) {
        try json.write([2]u16{ seen.arm_clock_mhz_min, seen.arm_clock_mhz_max });
    } else try json.write(null);
    try json.endObject();
}

fn writeProcessMetrics(json: *std.json.Stringify, metrics: ?proto.ExecMetrics) !void {
    const m = metrics orelse return json.write(null);
    try json.beginObject();
    try json.objectField("scope");
    try json.write("whole child process, including load and warm-up; CPU times sum across threads");
    try json.objectField("usage");
    if (m.flags & proto.ExecMetrics.flag_usage != 0) {
        try json.write(.{
            .user_ns = m.user_ns,
            .system_ns = m.system_ns,
            .minor_faults = m.minor_faults,
            .major_faults = m.major_faults,
            .max_rss_bytes = m.max_rss_bytes,
        });
    } else try json.write(null);
    try json.objectField("frequency_residency");
    if (m.flags & proto.ExecMetrics.flag_frequency != 0) {
        try json.beginObject();
        try json.objectField("scope");
        try json.write("whole CPU policy, including other processes; raw kernel ticks");
        try json.objectField("window_ns");
        try json.write(m.frequency_window_ns);
        try json.objectField("policies");
        try json.beginArray();
        for (m.policies[0..m.policy_count]) |policy| {
            try json.beginObject();
            try json.objectField("id");
            try json.write(policy.id);
            try json.objectField("bins");
            try json.beginArray();
            for (policy.bins[0..policy.count]) |bin| try json.write(.{ .khz = bin.khz, .ticks = bin.ticks });
            try json.endArray();
            try json.endObject();
        }
        try json.endArray();
        try json.endObject();
    } else try json.write(null);
    try json.endObject();
}

/// Human-readable form of the same result. Ratios are printed only
/// where both arms are complete, so a table can never show a number the
/// JSON refuses to.
pub fn writeTable(writer: *std.Io.Writer, result: Result) !void {
    // Device name, model path and engine labels all come from somewhere
    // else — the wire, the command line, a manifest — and this table is
    // written to a terminal. Same rule the screens follow: text we did
    // not write ourselves is filtered, never printed raw.
    try writer.writeAll("device   ");
    try tui.sanitize.write(writer, result.device);
    try writer.writeAll("\nmodel    ");
    try tui.sanitize.write(writer, result.model_path);
    try writer.writeByte('\n');
    if (result.model_sha256.len > 0) {
        try writer.print("sha256   {s}\n", .{result.model_sha256});
    }
    try writer.print(
        "policy   {d} reps ({s}), warm-up {s}, {d} threads, pp{d}/tg{d}\n\n",
        .{
            result.policy.reps,
            result.policy.stat.label(),
            if (result.policy.warmup) "excluded" else "off",
            result.policy.threads,
            result.policy.n_prompt,
            result.policy.n_generate,
        },
    );
    try writer.writeAll("engine           prefill tok/s   decode tok/s   vs baseline\n");
    for (result.arms) |arm| {
        const label = tui.cell.truncate(arm.label, 16);
        try tui.sanitize.write(writer, label);
        var pad = tui.cell.width(label);
        while (pad < 17) : (pad += 1) try writer.writeByte(' ');
        try writeMetric(writer, arm.prefill_tps);
        try writer.writeAll("   ");
        try writeMetric(writer, arm.decode_tps);
        try writer.writeAll("   ");
        if (arm.prefill_ratio) |prefill| {
            try writer.print("{d:.2}x pf / ", .{prefill});
        } else {
            try writer.writeAll("—      / ");
        }
        if (arm.decode_ratio) |decode| {
            try writer.print("{d:.2}x dec", .{decode});
        } else {
            try writer.writeAll("—      dec");
        }
        try writer.writeByte('\n');
        if (arm.prefill_ratio_reason) |why| try writer.print("  prefill ratio withheld ({s})\n", .{why});
        if (arm.decode_ratio_reason) |why| try writer.print("  decode ratio withheld ({s})\n", .{why});
        if (arm.prefill_stats) |stats| try writeSpread(writer, "prefill", stats);
        if (arm.decode_stats) |stats| try writeSpread(writer, "decode", stats);
    }

    var reported_header = false;
    for (result.arms) |arm| {
        for (arm.repetitions) |repetition| {
            if (repetition.failure == .none) continue;
            if (!reported_header) {
                try writer.writeAll("\nfailures\n");
                reported_header = true;
            }
            const round = if (repetition.round == 0) "warm-up" else "round";
            try writer.writeAll("  ");
            const id = tui.cell.truncate(arm.id, 10);
            try tui.sanitize.write(writer, id);
            var id_pad = tui.cell.width(id);
            while (id_pad < 11) : (id_pad += 1) try writer.writeByte(' ');
            try writer.print("{s} {d}: {s} ({s}, exit {d})\n", .{
                round,
                repetition.round,
                repetition.failure.label(),
                repetition.reason,
                repetition.exit_code,
            });
        }
    }
}

pub fn writeSpread(writer: *std.Io.Writer, metric: []const u8, stats: measurement_stats.Summary) !void {
    try writer.print("  {s}: {d} measured, range {d:.2}–{d:.2} tok/s; spread ", .{
        metric, stats.count, stats.min, stats.max,
    });
    if (stats.spread_pct) |spread| {
        try writer.print("{d:.2}% of mean\n", .{spread});
    } else {
        try writer.writeAll("unknown (one repetition)\n");
    }
}

fn writeMetric(writer: *std.Io.Writer, value: ?f64) !void {
    if (value) |number| {
        try writer.print("{d: >13.2}", .{number});
    } else {
        // An arm that lost a repetition prints nothing here rather than
        // a number derived from the repetitions that survived.
        try writer.writeAll("            —");
    }
}

const testing = std.testing;

test "variability excludes warm-up and disappears with an incomplete metric" {
    var reps = [_]Repetition{
        .{ .round = 0, .measured = false, .sample = .{ .decode_tps = 10000 } },
        .{ .round = 1, .measured = true, .sample = .{ .decode_tps = 90 } },
        .{ .round = 2, .measured = true, .sample = .{ .decode_tps = 110 } },
    };
    var arm: ArmResult = .{ .id = "zzz", .label = "zzz", .fidelity = .streaming, .repetitions = &reps };
    aggregate(&arm, .{ .reps = 2, .stat = .best }, .unverified);
    try testing.expectEqual(@as(?f64, 110), arm.decode_tps);
    try testing.expectEqual(@as(?f64, 20), arm.decode_stats.?.spread_pct);
    try testing.expect(arm.prefill_stats == null);
    reps[2].failure = .timeout;
    arm = .{ .id = "zzz", .label = "zzz", .fidelity = .streaming, .repetitions = &reps };
    aggregate(&arm, .{ .reps = 2 }, .unverified);
    try testing.expect(arm.decode_stats == null);
}

/// A transport that answers with canned output instead of a device, so
/// the ordering and aggregation rules can be tested exactly.
const FakeTransport = struct {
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
    /// Device conditions this arm reports on `conditions_round`; every
    /// other repetition reports none.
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
            return .{ .kind = .exited, .reason = .none, .exit_code = 0 };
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
        // Deliberately split: a summary parser has to survive chunking.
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
            .telemetry = if (reported) self.conditions else .{},
        };
    }
};

fn testPlan(policy: Policy) Plan {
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

test "engines alternate round-major so neither is permanently first" {
    // The order in the PRD: warm-up and round 1 in declared order, then
    // one rotation per round.
    try testing.expectEqual(@as(usize, 0), armForSlot(2, 0, 0));
    try testing.expectEqual(@as(usize, 1), armForSlot(2, 0, 1));
    try testing.expectEqual(@as(usize, 0), armForSlot(2, 1, 0));
    try testing.expectEqual(@as(usize, 1), armForSlot(2, 2, 0));
    try testing.expectEqual(@as(usize, 0), armForSlot(2, 2, 1));
    try testing.expectEqual(@as(usize, 0), armForSlot(2, 3, 0));

    // Three arms rotate rather than swap.
    try testing.expectEqual(@as(usize, 2), armForSlot(3, 3, 0));
    try testing.expectEqual(@as(usize, 0), armForSlot(3, 3, 1));
}

test "the warm-up runs, is recorded, and is never aggregated" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeTransport = .{
        // Warm-up is deliberately absurd: if it reached the mean, the
        // aggregate would not be 100/50.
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
    try testing.expectEqual(@as(?f64, 100), result.arms[0].prefill_tps);
    try testing.expectEqual(@as(?f64, 10), result.arms[0].decode_tps);
    try testing.expectEqual(@as(?f64, 50), result.arms[1].prefill_tps);
    try testing.expectEqual(@as(?f64, 5), result.arms[1].decode_tps);

    // Generic mapped fields carry no evidence of comparable work.
    try testing.expectEqual(@as(?f64, null), result.arms[0].decode_ratio);
    try testing.expectEqual(@as(?f64, null), result.arms[1].decode_ratio);
    try testing.expectEqual(@as(?f64, null), result.arms[1].prefill_ratio);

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

    // Every arm still ran every round — a failure is diagnosed, not
    // aborted around.
    try testing.expectEqual(@as(usize, 8), fake.order.items.len);
    try testing.expect(result.arms[0].complete);
    try testing.expect(!result.arms[1].complete);
    // Two good repetitions out of three is not a two-repetition result.
    try testing.expectEqual(@as(?f64, null), result.arms[1].decode_tps);
    try testing.expectEqual(@as(?f64, null), result.arms[1].decode_ratio);
    try testing.expectEqual(Failure.nonzero_exit, result.arms[1].repetitions[2].failure);
}

test "on a Linux device a throttled repetition is void; its numbers stay in the receipt" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeTransport = .{
        .prefill = .{ &.{ 10, 90, 100, 110 }, &.{ 5, 45, 50, 55 } },
        .decode = .{ &.{ 1, 9, 10, 11 }, &.{ 2, 4, 5, 6 } },
        .conditions_arm = 1,
        .conditions_round = 2,
        .conditions = .{ .firmware_samples = 40, .firmware_now = proto.firmware_soft_temp_limit },
    };
    defer fake.deinit();

    var plan = testPlan(.{ .reps = 3, .warmup = true, .stat = .mean });
    plan.conditions = .linux;
    const result = try execute(testing.allocator, arena.allocator(), plan, fake.transport(), null);

    try testing.expect(result.arms[0].complete);
    try testing.expect(!result.arms[1].complete);
    try testing.expectEqual(@as(?f64, null), result.arms[1].decode_tps);
    const throttled = result.arms[1].repetitions[2];
    try testing.expectEqual(Failure.conditions, throttled.failure);
    try testing.expectEqualStrings("firmware reported soft temperature limit", throttled.reason);
    // What the engine measured is kept, so the receipt shows the cost.
    try testing.expectEqual(@as(?f64, 5), throttled.sample.decode_tps);

    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    try writeJson(&output.writer, result);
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
        .conditions = .{ .swap_samples = 20, .swapped_out = true },
    };
    defer fake.deinit();

    var plan = testPlan(.{ .n_generate = 2, .reps = 3, .warmup = true, .stat = .mean });
    var arms = [_]ArmPlan{ plan.arms[0], plan.arms[1] };
    arms[0].parser = .zzz_binary;
    plan.arms = &arms;
    plan.conditions = .linux;
    const result = try execute(testing.allocator, arena.allocator(), plan, fake.transport(), null);
    try testing.expectEqualStrings("pages swapped out", result.arms[1].repetitions[1].reason);
    try testing.expect(result.arms[0].complete);
    try testing.expectEqual(@as(?f64, 10), result.arms[0].decode_tps);
}

test "an Android device's repetitions are not judged on the same conditions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeTransport = .{
        .prefill = .{ &.{ 10, 90, 100, 110 }, &.{ 5, 45, 50, 55 } },
        .decode = .{ &.{ 1, 9, 10, 11 }, &.{ 2, 4, 5, 6 } },
        .conditions_arm = 1,
        .conditions_round = 2,
        .conditions = .{ .swap_samples = 40, .swapped_out = true },
    };
    defer fake.deinit();

    const result = try execute(testing.allocator, arena.allocator(), testPlan(.{ .reps = 3 }), fake.transport(), null);
    try testing.expect(result.arms[1].complete);
    try testing.expectEqual(Failure.none, result.arms[1].repetitions[2].failure);
}

test "each condition that voids a run is named, and a clean run has none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(?[]const u8, null), try conditionsReason(a, .{}));
    // Clean, with the soft limit already hit some time before the run.
    try testing.expectEqual(@as(?[]const u8, null), try conditionsReason(a, .{
        .firmware_samples = 10,
        .firmware_since_boot_before = 0x8,
        .firmware_since_boot_after = 0x8,
    }));
    // Under-voltage came and went between samples: only "since boot"
    // shows it, and it is named once, not again as "now".
    try testing.expectEqualStrings("firmware reported between samples under-voltage", (try conditionsReason(a, .{
        .firmware_samples = 10,
        .firmware_since_boot_before = 0x8,
        .firmware_since_boot_after = 0x9,
    })).?);
    try testing.expectEqualStrings(
        "firmware reported ARM frequency capped, soft temperature limit; pages swapped out",
        (try conditionsReason(a, .{
            .firmware_samples = 10,
            .firmware_now = proto.firmware_arm_capped | proto.firmware_soft_temp_limit,
            .firmware_since_boot_before = 0,
            .firmware_since_boot_after = 0xa,
            .swap_samples = 10,
            .swapped_out = true,
        })).?,
    );
    // Pages coming back in, alone, are recorded and void nothing.
    try testing.expectEqual(@as(?[]const u8, null), try conditionsReason(a, .{ .swap_samples = 10, .swapped_in = true }));
    const unknown = (try conditionsReason(a, .{ .firmware_unreadable = true })).?;
    try testing.expect(std.mem.indexOf(u8, unknown, "video group") != null);
    try testing.expectEqualStrings(
        "throttle state unknown: a firmware read failed",
        (try conditionsReason(a, .{ .firmware_samples = 9, .firmware_read_failed = true })).?,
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
    try testing.expectEqual(@as(?f64, 110), result.arms[0].prefill_tps);
    try testing.expectEqual(@as(?f64, 11), result.arms[0].decode_tps);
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
    try writeJson(&output.writer, result);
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
    try testing.expectEqual(@as(?f64, null), result.arms[0].prefill_tps);
    try testing.expectEqual(@as(?f64, 10), result.arms[0].decode_tps);
    // Both raw metrics remain available.
    try testing.expectEqual(@as(?f64, 50), result.arms[1].prefill_tps);
    try testing.expectEqual(@as(?f64, null), result.arms[1].prefill_ratio);
    try testing.expectEqual(@as(?f64, null), result.arms[1].decode_ratio);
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
        // Two repetitions did happen; publishing their mean would be a
        // different measurement than the one the policy asked for.
        try testing.expectEqual(@as(?f64, null), arm.decode_tps);
        try testing.expectEqual(Failure.not_run, arm.repetitions[2].failure);
        try testing.expectEqualStrings("not run", arm.repetitions[2].reason);
        try testing.expectEqual(@as(u8, 3), arm.repetitions[3].round);
    }
}

/// Stops the run once `after` invocations have started.
const Stopper = struct {
    after: usize,
    started_count: usize = 0,

    fn recorder(self: *Stopper) Recorder {
        return .{ .context = self, .started = started, .stopRequested = stopRequested };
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
    var arms = [_]ArmPlan{ plan.arms[0], plan.arms[1] };
    arms[0].parser = .zzz_binary;
    plan.arms = &arms;

    _ = try execute(testing.allocator, arena.allocator(), plan, fake.transport(), watcher.recorder());

    // One update per distinct report, and none at all from the summary
    // arm — which is the difference the UI labels.
    try testing.expectEqual(@as(usize, 2), watcher.updates);
    try testing.expectEqual(@as(u8, 2), watcher.last.phase);
    try testing.expectEqual(@as(f64, 9), watcher.last.decode_tps);
}

const ProgressWatcher = struct {
    updates: usize = 0,
    last: parser_mod.Progress = .{ .phase = 255 },

    fn recorder(self: *ProgressWatcher) Recorder {
        return .{ .context = self, .progress = progress };
    }

    fn progress(context: *anyopaque, _: Invocation, update: parser_mod.Progress) void {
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

    fn run(self: *BinaryFixture, a: std.mem.Allocator) !Result {
        var plan = testPlan(.{ .n_prompt = 128, .n_generate = 32, .reps = 1, .warmup = false });
        var arms = [_]ArmPlan{ plan.arms[0], plan.arms[1] };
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
    try testing.expectEqual(Failure.no_result, partial.repetitions[0].failure);
    fixture.binary = bytes;
    fixture.extra = bytes[0..13];
    const run = try fixture.run(a);
    const result = run.arms[0];
    try testing.expect(!result.repetitions[0].valid());
    var json: std.Io.Writer.Allocating = .init(a);
    try writeJson(&json.writer, run);
    try testing.expect(std.mem.indexOf(u8, json.written(), "\"complete\": false") != null);
    try testing.expect(std.mem.indexOf(u8, json.written(), "\"failure\": \"no_result\"") != null);
    try testing.expect(!result.complete and result.decode_tps == null and result.prefill_tps == null and result.decode_ratio == null);
}

test "binary comparison rejects zero of 32 generated tokens" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const report: proto.EngineReport = .{ .phase = 2, .ts_ns = 1, .token_index = 0, .tokens_total = 32, .decode_tok_s = 42, .prefill_tok_s = 128 };
    var fixture: BinaryFixture = .{ .binary = std.mem.asBytes(&report) };
    const result = (try fixture.run(arena.allocator())).arms[0];
    try testing.expect(!result.complete and result.decode_tps == null and result.prefill_tps == null and result.decode_ratio == null);
}

test "binary comparison rejects terminal then exit 7 (control)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fixture: BinaryFixture = .{ .binary = std.mem.asBytes(&BinaryFixture.done), .code = 7 };
    const result = (try fixture.run(arena.allocator())).arms[0];
    try testing.expectEqual(Failure.nonzero_exit, result.repetitions[0].failure);
    try testing.expect(!result.complete and result.decode_tps == null and result.prefill_tps == null and result.decode_ratio == null);
}

test "comparison retains unverified raw phases without a ratio" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var plan = testPlan(.{ .reps = 1, .warmup = false, .n_prompt = 128, .n_generate = 32, .threads = 6 });
    var arms = [_]ArmPlan{ plan.arms[0], plan.arms[1] };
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
        try testing.expectEqual(40, arm.decode_tps.?);
        try testing.expect(arm.decode_ratio == null and arm.decode_ratio_reason != null);
    }

    fixture.rows = matched;
    report.token_index = 7;
    const early = try execute(testing.allocator, arena.allocator(), plan, transport, null);
    try testing.expectEqual(32, early.arms[0].decode_tps.?);
    try testing.expect(early.arms[1].decode_ratio == null);
    try testing.expectEqualStrings("early stop", early.arms[1].decode_ratio_reason.?);

    report.token_index = 32;
    arms[1].profile = .unverified;
    arms[1].argv = &.{ "custom", "-d", "12" };
    fixture.rows =
        \\[{"n_gen":32,"n_prompt":0,"n_depth":12,"n_threads":6,"avg_ts":50},
        \\ {"n_gen":32,"n_prompt":0,"n_depth":128,"n_threads":6,"avg_ts":40}]
    ;
    const custom = (try execute(testing.allocator, arena.allocator(), plan, transport, null)).arms[1];
    try testing.expectEqual(50, custom.decode_tps.?);
    try testing.expect(custom.decode_ratio == null);
}

test "comparison excludes a changing workload from the affected phase only" {
    var reps = [_]Repetition{
        .{ .round = 1, .measured = true, .sample = .{ .prefill_tps = 100, .decode_tps = 32, .decode_work = .{ .depth = 64 } } },
        .{ .round = 2, .measured = true, .sample = .{ .prefill_tps = 120, .decode_tps = 40, .decode_work = .{ .depth = 0 } } },
    };
    var arm: ArmResult = .{ .id = "test", .label = "test", .fidelity = .summary, .repetitions = &reps };
    aggregate(&arm, .{ .reps = 2 }, .unverified);
    try testing.expectEqual(110, arm.prefill_tps.?);
    try testing.expect(arm.decode_tps == null and arm.decode_stats == null and arm.decode_ratio_reason != null);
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
    try testing.expectEqual(@as(?f64, null), result.arms[1].decode_tps);
    // Unlike a run voided by its conditions, no number survives: it was
    // read from bytes the engine did not write in that order.
    try testing.expect(!result.arms[1].repetitions[2].sample.any());

    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    try writeJson(&output.writer, result);
    try testing.expect(std.mem.indexOf(u8, output.written(), "\"failure\": \"incomplete_output\"") != null);
    try testing.expect(std.mem.indexOf(u8, output.written(), "\"reason\": \"output chunks missing, repeated or out of order\"") != null);
}

test "failure labels are the ones stored receipts use" {
    const labels = [_][]const u8{
        "none",         "not_run",   "rejected",  "conditions",        "timeout",          "cancelled",
        "nonzero_exit", "no_result", "malformed", "incomplete_output", "output_too_large", "transport",
    };
    const failures = std.enums.values(Failure);
    try testing.expectEqual(labels.len, failures.len);
    for (labels, failures) |label, failure| try testing.expectEqualStrings(label, failure.label());
}

test "the most repetitions at the largest rate still have a mean and a ratio" {
    const largest: f64 = std.math.floatMax(f32);
    const smallest: f64 = std.math.floatTrueMin(f32);
    var fast: [reps_max]Repetition = undefined;
    var slow: [reps_max]Repetition = undefined;
    for (&fast, &slow, 1..) |*f, *s, round| {
        f.* = .{ .round = @intCast(round), .measured = true, .sample = .{ .decode_tps = largest, .decode_work = .{ .tokens = 32 } } };
        s.* = .{ .round = @intCast(round), .measured = true, .sample = .{ .decode_tps = smallest, .decode_work = .{ .tokens = 32 } } };
    }
    var arms = [_]ArmResult{
        .{ .id = "zzz", .label = "zzz", .fidelity = .streaming, .repetitions = &slow },
        .{ .id = "other", .label = "other", .fidelity = .streaming, .repetitions = &fast },
    };
    for (&arms) |*arm| aggregate(arm, .{ .reps = reps_max, .n_generate = 32 }, .zzz);
    applyRatios(&arms);
    try testing.expectEqual(largest, arms[1].decode_tps.?);
    try testing.expectEqual(largest / smallest, arms[1].decode_ratio.?);
    try testing.expect(std.math.isFinite(arms[1].decode_ratio.?));
}

test "a ratio needs a baseline it can divide by" {
    const Case = struct { value: f64, base: f64, ratio: ?f64 };
    for ([_]Case{
        .{ .value = 30, .base = 20, .ratio = 1.5 },
        .{ .value = 30, .base = 0, .ratio = null },
        .{ .value = 30, .base = std.math.nan(f64), .ratio = null },
        .{ .value = 30, .base = std.math.inf(f64), .ratio = null },
        .{ .value = 1e308, .base = 1e-45, .ratio = null },
    }) |case| {
        var arms = [_]ArmResult{
            .{ .id = "zzz", .label = "zzz", .fidelity = .streaming, .repetitions = &.{}, .decode_tps = case.base },
            .{ .id = "other", .label = "other", .fidelity = .summary, .repetitions = &.{}, .decode_tps = case.value },
        };
        applyRatios(&arms);
        try testing.expectEqual(case.ratio, arms[1].decode_ratio);
        try testing.expectEqual(case.ratio == null, arms[1].decode_ratio_reason != null);
    }
}

test "running out of memory ends the comparison; a lost probe only fails its repetition" {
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
    try testing.expectEqual(Failure.transport, lost.arms[0].repetitions[0].failure);
}

/// Both arms of one round, the second on a device that throttled.
fn compareOnce(gpa: std.mem.Allocator, arena: std.mem.Allocator) !void {
    var fake: FakeTransport = .{
        .prefill = .{ &.{ 0, 90 }, &.{ 0, 45 } },
        .decode = .{ &.{ 0, 9 }, &.{ 0, 4 } },
        .conditions_arm = 1,
        .conditions_round = 1,
        .conditions = .{ .firmware_samples = 40, .firmware_now = proto.firmware_soft_temp_limit },
    };
    defer fake.deinit();
    var plan = testPlan(.{ .reps = 1, .warmup = false });
    plan.conditions = .linux;
    const result = try execute(gpa, arena, plan, fake.transport(), null);
    try testing.expectEqual(Failure.none, result.arms[0].repetitions[0].failure);
    try testing.expectEqual(Failure.conditions, result.arms[1].repetitions[0].failure);
}

fn compareOnceInArena(arena: std.mem.Allocator) !void {
    return compareOnce(arena, arena);
}

test "running out of memory is never recorded as an engine's failure" {
    const failing_allocator = @import("failing_allocator.zig");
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
fn testArm(parser: manifest_mod.Parser) ArmPlan {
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
    parser: manifest_mod.Parser,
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
    for ([_]manifest_mod.Parser{ .zzz_binary, .json_object }) |parser| {
        var memory: testing.FailingAllocator = .init(testing.allocator, .{});
        var arena: std.heap.ArenaAllocator = .init(memory.allocator());
        defer arena.deinit();
        var fixture: LargestRun = .{ .parser = parser, .memory = &memory, .summary = summary };
        var plan = testPlan(.{ .reps = reps_max, .warmup = true });
        plan.arms = &@as([arms_max]ArmPlan, @splat(testArm(parser)));

        const result = try execute(memory.allocator(), arena.allocator(), plan, .{ .context = &fixture, .execute = LargestRun.send }, null);

        // The 136 repetitions take 600 KiB. A parse buffer kept for each
        // would take 34 MiB.
        const limit_bytes = 2 * 1024 * 1024;
        try testing.expect(fixture.held_max_bytes <= limit_bytes);
        try testing.expect(fixture.heldBytes() <= limit_bytes);

        for (result.arms, 1..) |arm, position| {
            // Rounds 1 to 16 average 8.5; the warm-up is left out.
            const base: f64 = @floatFromInt(position);
            try testing.expectEqual(100 * base + 8.5, arm.prefill_tps.?);
            try testing.expectEqual(10 * base + 8.5, arm.decode_tps.?);
            try testing.expectEqual(17, arm.repetitions.len);
            for (arm.repetitions, 0..) |repetition, round| {
                try testing.expectEqual(Failure.none, repetition.failure);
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
        failure: Failure = .none,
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
    fn check(self: *Replay, arena: std.mem.Allocator, parser: manifest_mod.Parser, recorder: ?Recorder) !void {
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
    for ([_]manifest_mod.Parser{ .zzz_binary, .json_object }, [_][]const u8{ report, summary }) |parser, output| {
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
        .{ .stdout = std.mem.asBytes(&finalReport(100, 20)) },
        .{
            .stdout = "{\"prefill_tps\": \"50.5\", \"decode_tps\": 10}",
            .telemetry = .{ .swap_samples = 20, .swapped_out = true },
        },
    } };
    var plan = testPlan(.{ .reps = 1, .warmup = false });
    var arms = [_]ArmPlan{ plan.arms[0], plan.arms[1] };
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
    try writeJson(&output.writer, result);
    try testing.expectEqualStrings(@embedFile("testdata/comparison-result.json"), output.written());
}
