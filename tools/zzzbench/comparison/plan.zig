//! What a comparison is asked to do: the engines, one policy for all of them,
//! and the order their runs take. Nothing here reads a file or a device.

const std = @import("std");
const engine_manifest = @import("../engine_manifest.zig");
const run_policy = @import("../run_policy.zig");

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

/// Measured repetitions of one engine, without its warm-up.
pub const reps_max: u8 = 16;
pub const arms_max: usize = 8;

/// What the engines are given to continue: a sequence of tokens of their own
/// making, `n_prompt` of them, or text someone typed.
pub const PromptKind = enum { synthetic, text };

pub const Policy = struct {
    reps: u8 = 3,
    warmup: bool = true,
    stat: Stat = .mean,
    threads: u32 = 4,
    n_prompt: u32 = 128,
    n_generate: u32 = 32,
    /// Enforced on the device, per repetition.
    timeout_ms: u32 = 300_000,
    prompt_kind: PromptKind = .synthetic,
    kernel: run_policy.Kernel = .auto,

    /// How many tokens each engine is asked to process before it generates.
    /// Null for text, which every engine encodes in its own way: `n_prompt`
    /// then says nothing about the run.
    pub fn promptTokens(self: Policy) ?u32 {
        return switch (self.prompt_kind) {
            .synthetic => self.n_prompt,
            .text => null,
        };
    }
};

/// Only the built-in synthetic invocations have known phase boundaries
/// and execution settings. Overrides can reuse an id or output format.
pub const Profile = enum { unverified, zzz, llama_empty, llama_depth };

pub const ArmPlan = struct {
    profile: Profile = .unverified,
    id: []const u8,
    label: []const u8,
    parser: engine_manifest.Parser,
    fidelity: engine_manifest.Fidelity,
    metrics: engine_manifest.Metrics = .{},
    argv: []const []const u8,
    /// `KEY=VALUE` entries, already in the shape the wire carries.
    environment: []const []const u8 = &.{},
    /// Digest of the executable `argv[0]` selected, taken where it runs: by
    /// this host or by the device. Empty if that could not hash it — recorded
    /// as empty rather than as the digest of something else.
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
    /// None, as on Android, whose probe reports no throttle state and where
    /// swapping is routine.
    unjudged,
    /// A Linux device, judged on what its probe sees: the firmware's
    /// throttle bits where it can read them (a Raspberry Pi), and swap.
    linux,

    pub fn label(self: Conditions) []const u8 {
        return @tagName(self);
    }
};

/// Which arm runs in `slot` of `round`. Round 0 (the warm-up) and every
/// odd round keep the declared order; each later round rotates by one,
/// so no engine is permanently first.
pub fn armForSlot(arm_count: usize, round: u8, slot: usize) usize {
    std.debug.assert(arm_count > 0);
    const rotation: usize = if (round == 0) 0 else (round - 1) % arm_count;
    return (slot + rotation) % arm_count;
}

test "engines alternate round-major so neither is permanently first" {
    try std.testing.expectEqual(@as(usize, 0), armForSlot(2, 0, 0));
    try std.testing.expectEqual(@as(usize, 1), armForSlot(2, 0, 1));
    try std.testing.expectEqual(@as(usize, 0), armForSlot(2, 1, 0));
    try std.testing.expectEqual(@as(usize, 1), armForSlot(2, 2, 0));
    try std.testing.expectEqual(@as(usize, 0), armForSlot(2, 2, 1));
    try std.testing.expectEqual(@as(usize, 0), armForSlot(2, 3, 0));

    try std.testing.expectEqual(@as(usize, 2), armForSlot(3, 3, 0));
    try std.testing.expectEqual(@as(usize, 0), armForSlot(3, 3, 1));
}
