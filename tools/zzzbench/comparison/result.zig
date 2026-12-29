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
    sample: engine_parser.Sample = .{},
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
    policy: plan_mod.Policy,
    conditions: plan_mod.Conditions = .unjudged,
    arms: []ArmResult,

    pub fn baseline(self: *const Result) *const ArmResult {
        return &self.arms[0];
    }
};

test "failure labels are the ones stored receipts use" {
    const labels = [_][]const u8{
        "none",         "not_run",   "rejected",  "conditions",        "timeout",          "cancelled",
        "nonzero_exit", "no_result", "malformed", "incomplete_output", "output_too_large", "transport",
    };
    const failures = std.enums.values(Failure);
    try std.testing.expectEqual(labels.len, failures.len);
    for (labels, failures) |label, failure| try std.testing.expectEqualStrings(label, failure.label());
}
