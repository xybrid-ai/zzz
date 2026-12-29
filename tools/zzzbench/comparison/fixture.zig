//! One synthetic comparison with a case of everything the outputs show. The
//! literal files in `testdata/` beside each format's test were written from it.

const plan_mod = @import("plan.zig");
const result_mod = @import("result.zig");

pub const plan: plan_mod.Plan = .{
    .run_id = 0x2a,
    .device = "test-device",
    .model_path = "/tmp/test_model.gguf",
    .model_sha256 = "deadbeef",
    .policy = .{ .reps = 2 },
    .conditions = .linux,
    .arms = &.{
        .{
            .profile = .zzz,
            .id = "zzz",
            .label = "zzz",
            .parser = .zzz_binary,
            .fidelity = .streaming,
            .argv = &.{ "/bench/zzz", "bench-run", "/tmp/test_model.gguf" },
            .binary_sha256 = "cafe",
        },
        .{
            .profile = .llama_empty,
            .id = "llamacpp",
            .label = "llama.cpp",
            .parser = .llama_bench_json,
            .fidelity = .summary,
            .argv = &.{ "/bench/llama-bench", "-m", "/tmp/test_model.gguf" },
            .environment = &.{ "LD_LIBRARY_PATH=/bench/lib", "HF_TOKEN=secret" },
        },
        .{
            .id = "other",
            .label = "Other | engine",
            .parser = .json_object,
            .fidelity = .summary,
            .metrics = .{ .prefill = "p", .decode = "d" },
            .argv = &.{"/bench/other"},
        },
    },
};

/// Where the manifest of each of `plan.arms` came from.
pub const sources = [_][]const u8{ "builtin:zzz.toml", "builtin:llamacpp.toml", "/etc/engines/other.toml" };

pub const result: result_mod.Result = .{
    .run_id = plan.run_id,
    .device = plan.device,
    .model_path = plan.model_path,
    .model_sha256 = plan.model_sha256,
    .policy = plan.policy,
    .conditions = plan.conditions,
    .arms = &arms,
};

/// The same comparison, had the probe been lost in the second engine's warm-up.
pub const cut_short: result_mod.Result = .{
    .run_id = plan.run_id,
    .device = plan.device,
    .model_path = plan.model_path,
    .model_sha256 = plan.model_sha256,
    .policy = plan.policy,
    .arms = &cut_short_arms,
};

// Variables because a `Result` holds mutable slices. No test writes to them.

var cut_short_arms = [_]result_mod.ArmResult{
    .{ .id = "zzz", .label = "zzz", .fidelity = .streaming, .repetitions = &before_loss },
    .{ .id = "llamacpp", .label = "llama.cpp", .fidelity = .summary, .repetitions = &at_loss },
    .{ .id = "other", .label = "Other | engine", .fidelity = .summary, .repetitions = &after_loss },
};

var before_loss = [_]result_mod.Repetition{
    .{ .round = 0, .measured = false, .sample = .{ .prefill_tps = 80, .decode_tps = 18 } },
    .{ .round = 1, .measured = true, .failure = .not_run, .reason = "not run" },
    .{ .round = 2, .measured = true, .failure = .not_run, .reason = "not run" },
};

var at_loss = [_]result_mod.Repetition{
    .{ .round = 0, .measured = false, .failure = .transport, .reason = "ClientDeadline" },
    .{ .round = 1, .measured = true, .failure = .not_run, .reason = "not run" },
    .{ .round = 2, .measured = true, .failure = .not_run, .reason = "not run" },
};

var after_loss = [_]result_mod.Repetition{
    .{ .round = 0, .measured = false, .failure = .not_run, .reason = "not run" },
    .{ .round = 1, .measured = true, .failure = .not_run, .reason = "not run" },
    .{ .round = 2, .measured = true, .failure = .not_run, .reason = "not run" },
};

var arms = [_]result_mod.ArmResult{
    .{
        .id = "zzz",
        .label = "zzz",
        .fidelity = .streaming,
        .repetitions = &baseline_repetitions,
        .metrics = .init(.{
            .prefill = .{ .tps = 100, .ratio = 1, .stats = .{ .count = 2, .min = 90, .max = 110, .mean = 100, .spread_pct = 20 } },
            .decode = .{ .tps = 20, .ratio = 1, .stats = .{ .count = 2, .min = 20, .max = 20, .mean = 20, .spread_pct = 0 } },
        }),
        .complete = true,
    },
    .{
        .id = "llamacpp",
        .label = "llama.cpp",
        .fidelity = .summary,
        .repetitions = &comparator_repetitions,
        .metrics = .init(.{
            .prefill = .{ .tps = 50, .ratio = 0.5, .stats = .{ .count = 2, .min = 49, .max = 51, .mean = 50, .spread_pct = 4 } },
            .decode = .{ .tps = 25, .ratio_reason = "different starting depth", .stats = .{ .count = 2, .min = 24, .max = 26, .mean = 25, .spread_pct = 8 } },
        }),
        .complete = true,
    },
    .{
        .id = "other",
        .label = "Other | engine",
        .fidelity = .summary,
        .repetitions = &failed_repetitions,
    },
};

var baseline_repetitions = [_]result_mod.Repetition{
    .{ .round = 0, .measured = false, .sample = .{ .prefill_tps = 80, .decode_tps = 18 }, .telemetry = .{ .samples = 4 } },
    .{
        .round = 1,
        .measured = true,
        .sample = .{ .prefill_tps = 90, .decode_tps = 20 },
        .telemetry = .{ .samples = 4, .firmware_samples = 4, .swap_samples = 4 },
        .metrics = .{ .flags = 1, .user_ns = 1_500_000, .system_ns = 250_000, .minor_faults = 12, .major_faults = 3, .max_rss_bytes = 4096 },
    },
    .{ .round = 2, .measured = true, .sample = .{ .prefill_tps = 110, .decode_tps = 20 }, .telemetry = .{ .samples = 4 } },
};

var comparator_repetitions = [_]result_mod.Repetition{
    .{ .round = 0, .measured = false, .failure = .timeout, .reason = "timeout", .exit_code = 137 },
    .{ .round = 1, .measured = true, .sample = .{ .prefill_tps = 49, .decode_tps = 24 }, .telemetry = .{ .samples = 4 } },
    .{ .round = 2, .measured = true, .sample = .{ .prefill_tps = 51, .decode_tps = 26 }, .telemetry = .{ .samples = 4 } },
};

var failed_repetitions = [_]result_mod.Repetition{
    .{ .round = 0, .measured = false, .telemetry = .{ .samples = 4 } },
    .{
        .round = 1,
        .measured = true,
        .failure = .conditions,
        .reason = "pages swapped out",
        .sample = .{ .prefill_tps = 70 },
        .telemetry = .{ .samples = 4, .swap_samples = 4, .swapped_out = true },
    },
    .{ .round = 2, .measured = true, .failure = .nonzero_exit, .exit_code = 7 },
};
