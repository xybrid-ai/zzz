//! What a comparison measured. The terminal table, the live screen,
//! `result.json` and `SUMMARY.md` all read this and work out no rate, ratio or
//! spread of their own, so they cannot disagree about one.

const std = @import("std");
const proto = @import("proto");

const engine_manifest = @import("../engine_manifest.zig");
const engine_parser = @import("../engine_parser.zig");
const exec_client = @import("../exec_client.zig");
const plan_mod = @import("plan.zig");

/// The two rates an engine is measured by, never combined into one.
pub const Phase = enum { prefill, decode };

/// In the order every output lists them.
pub const phases = [_]Phase{ .prefill, .decode };

/// Why a repetition is not a sample. The tag names are the `failure`
/// values in `result.json`, so stored receipts depend on them.
pub const Failure = enum {
    none,
    /// The comparison ended before this repetition: the operator stopped it, or
    /// the probe was lost.
    not_run,
    rejected,
    /// The run finished, but the device was in no state to measure:
    /// throttled, swapping, or in a state it would not show.
    /// `reason` names each condition; the numbers stay in the receipt.
    conditions,
    timeout,
    cancelled,
    nonzero_exit,
    no_result,
    malformed,
    /// A chunk of the output went missing, came twice or came out of order. No
    /// number is recorded, since what is left can parse into one the engine
    /// never printed.
    incomplete_output,
    output_too_large,
    /// Not the engine's failure: the probe went away or stopped answering, or
    /// the request did not fit it. `reason` names the error.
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
    sample: engine_parser.Sample = .{},
    failure: Failure = .none,
    /// The probe's own words, such as `disabled`, or ours where it had none.
    reason: []const u8 = "none",
    /// 0 also where no process is known to have ended.
    exit_code: i32 = 0,
    elapsed_ns: u64 = 0,
    stdout_bytes: u64 = 0,
    stderr_bytes: u64 = 0,
    /// Device conditions while this repetition ran.
    telemetry: exec_client.Telemetry = .{},

    pub fn valid(self: Repetition) bool {
        return self.failure == .none and self.sample.any();
    }
};

/// What the measured repetitions of one phase came to. A range describes
/// observed variation; it is not a confidence interval.
pub const Stats = struct {
    count: usize,
    min: f64,
    max: f64,
    mean: f64,
    /// (max - min) / mean * 100. Unknown with fewer than two samples.
    spread_pct: ?f64,
};

/// One phase of one engine. Refers to no memory of the run it came from, so a
/// copy stays valid after it.
pub const Metric = struct {
    /// By the policy's statistic. Null unless every measured repetition
    /// carried this phase.
    tps: ?f64 = null,
    /// `tps` against the baseline's.
    ratio: ?f64 = null,
    /// Why there is no ratio, always one of `aggregate.zig`'s own literals.
    ratio_reason: ?[]const u8 = null,
    stats: ?Stats = null,
};

pub const Metrics = std.EnumArray(Phase, Metric);

pub const ArmResult = struct {
    id: []const u8,
    label: []const u8,
    fidelity: engine_manifest.Fidelity,
    repetitions: []Repetition,
    metrics: Metrics = .initFill(.{}),
    /// Every measured repetition produced a sample. A metric can still be
    /// missing: it takes every one of them to carry it.
    complete: bool = false,

    /// The repetitions left when the comparison ended early, which are its last
    /// ones: an engine's rounds run in order.
    pub fn notRun(self: ArmResult) []const Repetition {
        for (self.repetitions, 0..) |repetition, index| {
            if (repetition.failure == .not_run) return self.repetitions[index..];
        }
        return &.{};
    }
};

pub const Result = struct {
    run_id: u64,
    device: []const u8,
    model_path: []const u8,
    model_sha256: []const u8,
    policy: plan_mod.Policy,
    conditions: plan_mod.Conditions = .unjudged,
    arms: []ArmResult,

    pub fn baseline(self: *const Result) *const ArmResult {
        return &self.arms[0];
    }

    /// Whether any engine has a rate for either phase. Without one there is
    /// nothing but failures to read.
    pub fn anyRate(self: Result) bool {
        for (self.arms) |arm| {
            for (arm.metrics.values) |metric| if (metric.tps != null) return true;
        }
        return false;
    }
};

test "one rate of one engine makes a result, and numbers that make up none do not" {
    const fixture = @import("fixture.zig");
    try std.testing.expect(fixture.result.anyRate());
    try std.testing.expect(!fixture.cut_short.anyRate());

    // One good repetition of two.
    var repetitions = [_]Repetition{
        .{ .round = 1, .measured = true, .sample = .{ .decode_tps = 20 } },
        .{ .round = 2, .measured = true, .failure = .timeout },
    };
    var arms = [_]ArmResult{
        .{ .id = "zzz", .label = "zzz", .fidelity = .streaming, .repetitions = &repetitions },
        .{ .id = "llamacpp", .label = "llama.cpp", .fidelity = .summary, .repetitions = &repetitions },
    };
    var result = fixture.result;
    result.arms = &arms;
    try std.testing.expect(!result.anyRate());
    for (std.enums.values(Phase)) |phase| {
        arms[1].metrics = .initFill(.{});
        arms[1].metrics.set(phase, .{ .tps = 20 });
        try std.testing.expect(result.anyRate());
    }
}

test "failure labels are the ones stored receipts use" {
    const labels = [_][]const u8{
        "none",         "not_run",   "rejected",  "conditions",        "timeout",          "cancelled",
        "nonzero_exit", "no_result", "malformed", "incomplete_output", "output_too_large", "transport",
    };
    const failures = std.enums.values(Failure);
    try std.testing.expectEqual(labels.len, failures.len);
    for (labels, failures) |label, failure| try std.testing.expectEqualStrings(label, failure.label());
}
