//! From repetitions to numbers: one rate per engine and phase, how far its
//! repetitions spread, and whether it may be divided by the baseline's.
//!
//! Descriptive statistics over measured repetitions, never over progress
//! ticks. An arm short of a repetition publishes no aggregate, and a rate
//! whose workload is unproven or different publishes no ratio.

const std = @import("std");

const engine = @import("../engine.zig");
const engine_parser = @import("../engine_parser.zig");
const plan_mod = @import("plan.zig");
const result_mod = @import("result.zig");

/// Fills in what the repetitions of `arms` come to. `arms` are the results of
/// `plan.arms`, in the same order, with every repetition recorded.
pub fn apply(arms: []result_mod.ArmResult, plan: plan_mod.Plan) void {
    for (arms, plan.arms) |*arm, planned| aggregateArm(arm, plan.policy, planned.profile);
    applyRatios(arms);
    // After the ratios, whose reasons another engine may get from the baseline.
    for (arms) |*arm| explainMissing(arm);
}

/// Without a failed repetition there is nothing else to say why an engine that
/// reported a phase has no rate for it.
fn explainMissing(arm: *result_mod.ArmResult) void {
    if (!arm.complete) return;
    for (result_mod.phases) |phase| {
        const metric = arm.metrics.getPtr(phase);
        if (metric.tps != null or metric.ratio_reason != null) continue;
        if (Samples.collect(arm.repetitions, phase).count > 0) metric.ratio_reason = "no rate in some repetitions";
    }
}

fn aggregateArm(arm: *result_mod.ArmResult, policy: plan_mod.Policy, profile: plan_mod.Profile) void {
    var measured: usize = 0;
    var valid: usize = 0;
    for (arm.repetitions) |repetition| {
        if (!repetition.measured) continue;
        measured += 1;
        if (repetition.valid()) valid += 1;
    }
    // Every measured repetition, or no aggregate at all.
    arm.complete = measured == policy.reps and valid == measured and valid > 0;
    for (result_mod.phases) |phase| {
        const samples: Samples = .collect(arm.repetitions, phase);
        const metric = arm.metrics.getPtr(phase);
        metric.ratio_reason = samples.incomparable;
        // The same for each metric: every measured repetition has to carry it.
        if (!arm.complete or samples.count < valid or samples.incomparable != null) continue;
        const rates = samples.rates[0..samples.count];
        metric.* = .{
            .tps = combine(rates, policy.stat),
            .ratio_reason = unverified(profile, policy, samples.work.?, phase),
            .stats = summarize(rates),
        };
    }
}

/// One phase of an arm's measured repetitions, without those that failed.
const Samples = struct {
    rates: [plan_mod.reps_max]f64 = undefined,
    count: usize = 0,
    /// What the last of them timed.
    work: ?engine_parser.Work = null,
    /// Why no single rate or ratio can stand for all of them.
    incomparable: ?[]const u8 = null,

    fn collect(repetitions: []const result_mod.Repetition, phase: result_mod.Phase) Samples {
        var samples: Samples = .{};
        for (repetitions) |repetition| {
            if (!repetition.measured or !repetition.valid()) continue;
            const tps, const work = switch (phase) {
                .prefill => .{ repetition.sample.prefill_tps, repetition.sample.prefill_work },
                .decode => .{ repetition.sample.decode_tps, repetition.sample.decode_work },
            };
            if (work.ambiguous) samples.incomparable = "ambiguous rows";
            samples.rates[samples.count] = tps orelse continue;
            samples.count += 1;
            if (samples.work) |earlier| {
                if (!std.meta.eql(earlier, work)) samples.incomparable = "work changed between repetitions";
            }
            samples.work = work;
        }
        return samples;
    }
};

/// Null for no values, and for any that is not a rate.
fn summarize(values: []const f64) ?result_mod.Stats {
    if (values.len == 0) return null;
    var low = values[0];
    var high = values[0];
    var mean: f64 = 0;
    for (values, 0..) |value, i| {
        if (!engine.validTokS(value)) return null;
        low = @min(low, value);
        high = @max(high, value);
        mean += (value - mean) / @as(f64, @floatFromInt(i + 1));
    }
    return .{
        .count = values.len,
        .min = low,
        .max = high,
        .mean = mean,
        .spread_pct = if (values.len > 1) (high - low) / mean * 100 else null,
    };
}

/// Every sample's rate passed `engine.validTokS`, so none is past the f32
/// range and no sum of `plan_mod.reps_max` of them overflows.
fn combine(values: []const f64, stat: plan_mod.Stat) f64 {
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

/// Why a rate of `phase` cannot be compared to another engine's, or null when
/// it can: `work` has to show that it timed what `policy` asks for.
fn unverified(profile: plan_mod.Profile, policy: plan_mod.Policy, work: engine_parser.Work, phase: result_mod.Phase) ?[]const u8 {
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

fn applyRatios(arms: []result_mod.ArmResult) void {
    // A copy, because the baseline is measured against itself too.
    const baseline = arms[0].metrics;
    for (arms) |*arm| {
        for (result_mod.phases) |phase| applyRatio(arm.metrics.getPtr(phase), baseline.get(phase));
    }
}

fn applyRatio(metric: *result_mod.Metric, baseline: result_mod.Metric) void {
    const numerator = metric.tps orelse return;
    if (metric.ratio_reason != null) return;
    if (baseline.ratio_reason) |reason| {
        metric.ratio_reason = reason;
        return;
    }
    const denominator = baseline.tps orelse {
        metric.ratio_reason = "missing baseline";
        return;
    };
    // Dividing by anything else can give infinity or NaN, which JSON does not
    // have.
    if (!engine.validTokS(denominator) or !engine.validTokS(numerator)) {
        metric.ratio_reason = "rate out of range";
        return;
    }
    metric.ratio = numerator / denominator;
}

const testing = std.testing;

test "variability excludes warm-up and disappears with an incomplete metric" {
    var reps = [_]result_mod.Repetition{
        .{ .round = 0, .measured = false, .sample = .{ .decode_tps = 10000 } },
        .{ .round = 1, .measured = true, .sample = .{ .decode_tps = 90 } },
        .{ .round = 2, .measured = true, .sample = .{ .decode_tps = 110 } },
    };
    var arm: result_mod.ArmResult = .{ .id = "zzz", .label = "zzz", .fidelity = .streaming, .repetitions = &reps };
    aggregateArm(&arm, .{ .reps = 2, .stat = .best }, .unverified);
    try testing.expectEqual(@as(?f64, 110), arm.metrics.get(.decode).tps);
    try testing.expectEqual(@as(?f64, 20), arm.metrics.get(.decode).stats.?.spread_pct);
    try testing.expect(arm.metrics.get(.prefill).stats == null);
    reps[2].failure = .timeout;
    arm = .{ .id = "zzz", .label = "zzz", .fidelity = .streaming, .repetitions = &reps };
    aggregateArm(&arm, .{ .reps = 2 }, .unverified);
    try testing.expect(arm.metrics.get(.decode).stats == null);
}

test "a rate that some good repetitions lack is explained wherever the result is written" {
    const work: engine_parser.Work = .{ .tokens = 32 };
    var uneven = [_]result_mod.Repetition{
        .{ .round = 1, .measured = true, .sample = .{ .prefill_tps = 100 } },
        .{ .round = 2, .measured = true, .sample = .{ .decode_tps = 20, .decode_work = work } },
    };
    var even = [_]result_mod.Repetition{
        .{ .round = 1, .measured = true, .sample = .{ .decode_tps = 20, .decode_work = work } },
        .{ .round = 2, .measured = true, .sample = .{ .decode_tps = 20, .decode_work = work } },
    };
    const fixture = @import("fixture.zig");
    var planned = [_]plan_mod.ArmPlan{ fixture.plan.arms[0], fixture.plan.arms[0] };
    for (&planned) |*arm| arm.profile = .zzz;
    var plan = fixture.plan;
    plan.arms = &planned;
    const reason = "no rate in some repetitions";

    for ([_][2][]result_mod.Repetition{ .{ &uneven, &uneven }, .{ &uneven, &even } }) |repetitions| {
        var arms = [_]result_mod.ArmResult{
            .{ .id = "zzz", .label = "zzz", .fidelity = .streaming, .repetitions = repetitions[0] },
            .{ .id = "other", .label = "other", .fidelity = .streaming, .repetitions = repetitions[1] },
        };
        apply(&arms, plan);
        const both = repetitions[1].ptr == &uneven;
        for (result_mod.phases) |phase| {
            try testing.expectEqualStrings(reason, arms[0].metrics.get(phase).ratio_reason orelse "none");
            // An engine with a rate of its own has none to compare it to, and one
            // that never reports a phase is not short of a repetition.
            const other = if (both) reason else if (phase == .decode) "missing baseline" else "none";
            try testing.expectEqualStrings(other, arms[1].metrics.get(phase).ratio_reason orelse "none");
        }

        var result = fixture.result;
        result.arms = &arms;
        try testing.expectEqual(!both, result.anyRate());
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try @import("table.zig").write(&out.writer, result);
        try @import("json.zig").writeResult(&out.writer, result);
        try @import("markdown.zig").write(&out.writer, result, .{});
        try testing.expectEqual(@as(usize, if (both) 12 else 6), std.mem.count(u8, out.written(), reason));
    }
}

test "comparison excludes a changing workload from the affected phase only" {
    var reps = [_]result_mod.Repetition{
        .{ .round = 1, .measured = true, .sample = .{ .prefill_tps = 100, .decode_tps = 32, .decode_work = .{ .depth = 64 } } },
        .{ .round = 2, .measured = true, .sample = .{ .prefill_tps = 120, .decode_tps = 40, .decode_work = .{ .depth = 0 } } },
    };
    var arm: result_mod.ArmResult = .{ .id = "test", .label = "test", .fidelity = .summary, .repetitions = &reps };
    aggregateArm(&arm, .{ .reps = 2 }, .unverified);
    try testing.expectEqual(110, arm.metrics.get(.prefill).tps.?);
    try testing.expect(arm.metrics.get(.decode).tps == null and arm.metrics.get(.decode).stats == null and arm.metrics.get(.decode).ratio_reason != null);
}

test "a phase missing from one measured repetition gets no rate, and the other keeps its own" {
    var baseline = [_]result_mod.Repetition{
        .{ .round = 1, .measured = true, .sample = .{ .prefill_tps = 100, .decode_tps = 20, .decode_work = .{ .tokens = 32 } } },
        .{ .round = 2, .measured = true, .sample = .{ .prefill_tps = 100, .decode_tps = 20, .decode_work = .{ .tokens = 32 } } },
    };
    var partial = [_]result_mod.Repetition{
        .{ .round = 1, .measured = true, .sample = .{ .prefill_tps = 300, .decode_tps = 30, .decode_work = .{ .tokens = 32 } } },
        .{ .round = 2, .measured = true, .sample = .{ .decode_tps = 50, .decode_work = .{ .tokens = 32 } } },
    };
    var arms = [_]result_mod.ArmResult{
        .{ .id = "zzz", .label = "zzz", .fidelity = .streaming, .repetitions = &baseline },
        .{ .id = "other", .label = "other", .fidelity = .streaming, .repetitions = &partial },
    };
    for (&arms) |*arm| aggregateArm(arm, .{ .reps = 2, .n_generate = 32 }, .zzz);
    applyRatios(&arms);
    try testing.expect(arms[1].complete);
    try testing.expectEqual(result_mod.Metric{}, arms[1].metrics.get(.prefill));
    try testing.expectEqual(40, arms[1].metrics.get(.decode).tps);
    try testing.expectEqual(2, arms[1].metrics.get(.decode).stats.?.count);
    try testing.expectEqual(2, arms[1].metrics.get(.decode).ratio);
}

test "a phase with ambiguous rows in one repetition gets no rate, and says why" {
    var reps = [_]result_mod.Repetition{
        .{ .round = 1, .measured = true, .sample = .{ .prefill_tps = 100, .decode_tps = 20 } },
        .{ .round = 2, .measured = true, .sample = .{ .decode_tps = 20, .prefill_work = .{ .ambiguous = true } } },
    };
    var arm: result_mod.ArmResult = .{ .id = "zzz", .label = "zzz", .fidelity = .streaming, .repetitions = &reps };
    aggregateArm(&arm, .{ .reps = 2 }, .unverified);
    const prefill = arm.metrics.get(.prefill);
    try testing.expect(prefill.tps == null and prefill.stats == null and prefill.ratio == null);
    try testing.expectEqualStrings("ambiguous rows", prefill.ratio_reason orelse "none");
    try testing.expectEqual(20, arm.metrics.get(.decode).tps);
}

test "the most repetitions at the largest rate still have a mean and a ratio" {
    const largest: f64 = std.math.floatMax(f32);
    const smallest: f64 = std.math.floatTrueMin(f32);
    var fast: [plan_mod.reps_max]result_mod.Repetition = undefined;
    var slow: [plan_mod.reps_max]result_mod.Repetition = undefined;
    for (&fast, &slow, 1..) |*f, *s, round| {
        f.* = .{ .round = @intCast(round), .measured = true, .sample = .{ .decode_tps = largest, .decode_work = .{ .tokens = 32 } } };
        s.* = .{ .round = @intCast(round), .measured = true, .sample = .{ .decode_tps = smallest, .decode_work = .{ .tokens = 32 } } };
    }
    var arms = [_]result_mod.ArmResult{
        .{ .id = "zzz", .label = "zzz", .fidelity = .streaming, .repetitions = &slow },
        .{ .id = "other", .label = "other", .fidelity = .streaming, .repetitions = &fast },
    };
    for (&arms) |*arm| aggregateArm(arm, .{ .reps = plan_mod.reps_max, .n_generate = 32 }, .zzz);
    applyRatios(&arms);
    try testing.expectEqual(largest, arms[1].metrics.get(.decode).tps.?);
    try testing.expectEqual(largest / smallest, arms[1].metrics.get(.decode).ratio.?);
    try testing.expect(std.math.isFinite(arms[1].metrics.get(.decode).ratio.?));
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
        var arms = [_]result_mod.ArmResult{
            .{ .id = "zzz", .label = "zzz", .fidelity = .streaming, .repetitions = &.{}, .metrics = .init(.{ .prefill = .{}, .decode = .{ .tps = case.base } }) },
            .{ .id = "other", .label = "other", .fidelity = .summary, .repetitions = &.{}, .metrics = .init(.{ .prefill = .{}, .decode = .{ .tps = case.value } }) },
        };
        applyRatios(&arms);
        try testing.expectEqual(case.ratio, arms[1].metrics.get(.decode).ratio);
        try testing.expectEqual(case.ratio == null, arms[1].metrics.get(.decode).ratio_reason != null);
    }
}

test "observed spread is independent of the selected headline statistic" {
    const result = summarize(&.{ 90, 100, 110 }).?;
    try testing.expectEqual(@as(usize, 3), result.count);
    try testing.expectEqual(@as(f64, 100), result.mean);
    try testing.expectEqual(@as(?f64, 20), result.spread_pct);
}

test "one repetition cannot establish stability and invalid samples cannot become zero" {
    try testing.expect(summarize(&.{100}).?.spread_pct == null);
    try testing.expect(summarize(&.{}) == null);
    try testing.expect(summarize(&.{ 100, 0 }) == null);
    try testing.expect(summarize(&.{ 100, std.math.nan(f64) }) == null);
    try testing.expect(summarize(&.{ 100, std.math.inf(f64) }) == null);
    // Finite here, infinite in the f32 a report or the screen would hold.
    try testing.expect(summarize(&.{ 100, 1e39 }) == null);
}
