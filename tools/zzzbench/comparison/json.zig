//! `result.json` and `plan.json`. Stored receipts and scripts read these keys
//! in this order, so neither changes without them.

const std = @import("std");
const proto = @import("proto");

const exec_client = @import("../exec_client.zig");
const plan_mod = @import("plan.zig");
const tty = @import("../tty.zig");
const result_mod = @import("result.zig");

/// Value placeholder for an environment entry whose name is not on the
/// safe list below.
const redacted = "<redacted>";

/// Environment names whose *values* are written to the receipt in full.
///
/// This is an allowlist, not a denylist, because a denylist only hides
/// the secrets someone thought of: `HF_TOKEN` and `API_KEY` are caught
/// by any list, `GITHUB_PAT` and `NGC_CLI_ORG` are not, and the receipt
/// is a file the docs tell you to paste into a review. Everything here
/// is a path or a tuning knob whose value is part of the measurement and
/// carries no credential. Every other key is still *named* in the
/// receipt — a reviewer can see that it was set, and ask — with its
/// value replaced.
///
/// Add to this list when an adapter needs a value to be auditable, not
/// when it needs a value to be convenient.
const value_safe_environment = [_][]const u8{
    "LD_LIBRARY_PATH",
    "LD_PRELOAD",
    "PATH",
    "TMPDIR",
    "OMP_NUM_THREADS",
    "OMP_PROC_BIND",
    "OMP_PLACES",
    "GOMP_CPU_AFFINITY",
    "MKL_NUM_THREADS",
    "OPENBLAS_NUM_THREADS",
    "GGML_NTHREADS",
    "LLAMA_CACHE",
    "ADSP_LIBRARY_PATH",
    "ZZZ_KERNEL",
    "ZZZ_THREADS",
};

/// The `result.json` of a receipt, which `zzzbench compare --json` also prints.
pub fn writeResult(writer: *std.Io.Writer, result: result_mod.Result) std.Io.Writer.Error!void {
    var escaper: tty.JsonEscaper = .{ .out = writer };
    var json: std.json.Stringify = .{ .writer = &escaper.interface, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try json.objectField("run_id");
    try json.write(result.run_id);
    try json.objectField("device");
    try tty.writeJson(&json, result.device);
    try json.objectField("model_path");
    try tty.writeJson(&json, result.model_path);
    try json.objectField("model_sha256");
    try tty.writeJson(&json, result.model_sha256);

    try writePolicy(&json, result.policy);

    try json.objectField("conditions");
    try json.write(result.conditions.label());

    try json.objectField("baseline");
    try tty.writeJson(&json, result.baseline().id);

    try json.objectField("engines");
    try json.beginArray();
    for (result.arms) |arm| {
        try json.beginObject();
        try json.objectField("id");
        try tty.writeJson(&json, arm.id);
        try json.objectField("label");
        try tty.writeJson(&json, arm.label);
        try json.objectField("fidelity");
        try json.write(@tagName(arm.fidelity));
        try json.objectField("complete");
        try json.write(arm.complete);
        // `prefill_tps`, `decode_tps`, `prefill_ratio` and so on.
        inline for (.{ "tps", "ratio", "ratio_reason", "stats" }) |field| {
            inline for (result_mod.phases) |phase| {
                try json.objectField(@tagName(phase) ++ "_" ++ field);
                try tty.writeJson(&json, @field(arm.metrics.get(phase), field));
            }
        }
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
            try tty.writeJson(&json, repetition.reason);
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
                // Not sampled is not zero.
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

/// The `plan.json` of a receipt. `sources` name the manifest each arm came
/// from, in the plan's order.
pub fn writePlan(
    writer: *std.Io.Writer,
    plan: plan_mod.Plan,
    sources: []const []const u8,
) std.Io.Writer.Error!void {
    var escaper: tty.JsonEscaper = .{ .out = writer };
    var json: std.json.Stringify = .{ .writer = &escaper.interface, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try json.objectField("run_id");
    try json.write(plan.run_id);
    try json.objectField("device");
    try tty.writeJson(&json, plan.device);
    try json.objectField("model_path");
    try tty.writeJson(&json, plan.model_path);
    try json.objectField("model_sha256");
    try tty.writeJson(&json, plan.model_sha256);
    try writePolicy(&json, plan.policy);
    try json.objectField("conditions");
    try json.write(plan.conditions.label());
    try json.objectField("manifest_sources");
    try tty.writeJson(&json, sources);
    try json.objectField("baseline");
    try tty.writeJson(&json, plan.arms[0].id);

    try json.objectField("order");
    try json.beginArray();
    const first_round: u8 = if (plan.policy.warmup) 0 else 1;
    var round: u8 = first_round;
    while (round <= plan.policy.reps) : (round += 1) {
        for (0..plan.arms.len) |slot| {
            const index = plan_mod.armForSlot(plan.arms.len, round, slot);
            try json.beginObject();
            try json.objectField("round");
            try json.write(round);
            try json.objectField("engine");
            try tty.writeJson(&json, plan.arms[index].id);
            try json.objectField("measured");
            try json.write(round > 0);
            try json.endObject();
        }
    }
    try json.endArray();

    try json.objectField("engines");
    try json.beginArray();
    for (plan.arms) |arm| {
        try json.beginObject();
        try json.objectField("id");
        try tty.writeJson(&json, arm.id);
        try json.objectField("label");
        try tty.writeJson(&json, arm.label);
        try json.objectField("parser");
        try json.write(arm.parser.label());
        try json.objectField("fidelity");
        try json.write(@tagName(arm.fidelity));
        try json.objectField("argv");
        try tty.writeJson(&json, arm.argv);
        try json.objectField("environment");
        try json.beginArray();
        var redacted_buf: [256]u8 = undefined;
        for (arm.environment) |entry| try tty.writeJson(&json, redact(entry, &redacted_buf));
        try json.endArray();
        // Without the fields a `json-object` adapter's rates were read from,
        // its raw output does not tell them.
        try json.objectField("metrics");
        try json.beginObject();
        try json.objectField("prefill");
        try tty.writeJson(&json, arm.metrics.prefill);
        try json.objectField("decode");
        try tty.writeJson(&json, arm.metrics.decode);
        try json.endObject();
        // The path alone would not tell which build of the engine ran.
        try json.objectField("binary_sha256");
        try tty.writeJson(&json, arm.binary_sha256);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try writer.writeByte('\n');
}

/// `n_prompt` is null for a text prompt, whose length the engines work out.
fn writePolicy(json: *std.json.Stringify, policy: plan_mod.Policy) std.Io.Writer.Error!void {
    try json.objectField("policy");
    try json.write(.{
        .reps = policy.reps,
        .warmup = policy.warmup,
        .stat = policy.stat,
        .threads = policy.threads,
        .n_prompt = policy.promptTokens(),
        .n_generate = policy.n_generate,
        .timeout_ms = policy.timeout_ms,
        .prompt_kind = policy.prompt_kind,
        .kernel = policy.kernel,
    });
}

/// A Raspberry Pi firmware's view of the run, or null where no frame
/// carried one. Bits are `proto.firmware_*`, written as hex.
fn writeFirmware(json: *std.json.Stringify, seen: exec_client.Telemetry) std.Io.Writer.Error!void {
    try json.objectField("firmware");
    if (!seen.sawFirmware()) return json.write(null);
    try json.beginObject();
    try json.objectField("samples");
    try json.write(seen.firmware_samples);
    try json.objectField("unreadable");
    try json.write(seen.firmware_unreadable);
    try json.objectField("read_failed");
    try json.write(seen.firmware_read_failed);
    try json.objectField("throttle_now");
    try json.print("\"0x{x}\"", .{seen.firmware_now});
    try json.objectField("since_boot");
    if (seen.firmware_since_boot_before) |before| {
        try json.beginArray();
        try json.print("\"0x{x}\"", .{before});
        // Only a frame of the run itself says what they were after it.
        if (seen.firmware_samples > 0) try json.print("\"0x{x}\"", .{seen.firmware_since_boot_after}) else try json.write(null);
        try json.endArray();
    } else try json.write(null);
    try json.objectField("arm_clock_mhz");
    if (seen.sawArmClock()) {
        try json.write([2]u16{ seen.arm_clock_mhz_min, seen.arm_clock_mhz_max });
    } else try json.write(null);
    try json.endObject();
}

fn writeProcessMetrics(json: *std.json.Stringify, metrics: ?proto.ExecMetrics) std.Io.Writer.Error!void {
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

/// `entry`, or `KEY=<redacted>` in `out` when its name is not in
/// `value_safe_environment`: a credential can have any name, and a receipt
/// gets passed on. The result borrows from whichever it is.
fn redact(entry: []const u8, out: []u8) []const u8 {
    const equals = std.mem.indexOfScalar(u8, entry, '=') orelse return redacted;
    const key = entry[0..equals];
    for (value_safe_environment) |safe| {
        // Case counts: `path` is another variable than `PATH`.
        if (std.mem.eql(u8, key, safe)) return entry;
    }
    return std.fmt.bufPrint(out, "{s}={s}", .{ key, redacted }) catch redacted;
}

test "secret-looking environment entries are redacted, ordinary ones are not" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "LD_LIBRARY_PATH=/data/local/tmp/lib",
        redact("LD_LIBRARY_PATH=/data/local/tmp/lib", &buf),
    );
    try std.testing.expectEqualStrings(
        "OMP_NUM_THREADS=8",
        redact("OMP_NUM_THREADS=8", &buf),
    );
    // Anything else keeps its name and loses its value.
    try std.testing.expectEqualStrings("HF_TOKEN=<redacted>", redact("HF_TOKEN=hf_secret", &buf));
    try std.testing.expectEqualStrings("GITHUB_PAT=<redacted>", redact("GITHUB_PAT=ghp_x", &buf));
    try std.testing.expectEqualStrings("NGC_CLI_ORG=<redacted>", redact("NGC_CLI_ORG=acme", &buf));
    try std.testing.expectEqualStrings("path=<redacted>", redact("path=/tmp/secret", &buf));
    try std.testing.expectEqualStrings("Ld_Preload=<redacted>", redact("Ld_Preload=x", &buf));
    try std.testing.expectEqualStrings(redacted, redact("no_equals_sign", &buf));
}

test "a plan is recorded byte for byte" {
    const fixture = @import("fixture.zig");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writePlan(&out.writer, fixture.plan, &fixture.sources);
    try std.testing.expectEqualStrings(@embedFile("../testdata/comparison-plan.json"), out.written());
}

test "a result is recorded byte for byte, each phase under its own name" {
    const fixture = @import("fixture.zig");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeResult(&out.writer, fixture.result);
    try std.testing.expectEqualStrings(@embedFile("../testdata/comparison-fixture-result.json"), out.written());
}

test "a text prompt is recorded as one, without a prompt length that was not used" {
    const fixture = @import("fixture.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var plan = fixture.plan;
    plan.policy.prompt_kind = .text;
    plan.policy.kernel = .scalar;
    var plan_out: std.Io.Writer.Allocating = .init(arena);
    try writePlan(&plan_out.writer, plan, &fixture.sources);
    var result = fixture.result;
    result.policy = plan.policy;
    var result_out: std.Io.Writer.Allocating = .init(arena);
    try writeResult(&result_out.writer, result);

    const Case = struct { text: []const u8, synthetic: []const u8 };
    for ([_]Case{
        .{ .text = plan_out.written(), .synthetic = @embedFile("../testdata/comparison-plan.json") },
        .{ .text = result_out.written(), .synthetic = @embedFile("../testdata/comparison-fixture-result.json") },
    }) |case| {
        var expected = case.synthetic;
        for ([_][2][]const u8{
            .{ "\"n_prompt\": 128", "\"n_prompt\": null" },
            .{ "\"prompt_kind\": \"synthetic\"", "\"prompt_kind\": \"text\"" },
            .{ "\"kernel\": \"auto\"", "\"kernel\": \"scalar\"" },
        }) |pair| expected = try std.mem.replaceOwned(u8, arena, expected, pair[0], pair[1]);
        try std.testing.expectEqualStrings(expected, case.text);
    }
}

/// `value` is a string and holds `expected`. Reading it as a `[]const u8`
/// would not tell: `std.json` takes an array of bytes for one.
fn expectString(expected: []const u8, value: ?std.json.Value) !void {
    try std.testing.expectEqual(.string, std.meta.activeTag(value.?));
    try std.testing.expectEqualStrings(expected, value.?.string);
}

test "text that is not valid UTF-8 is a string all the same, wherever it came from" {
    const fixture = @import("fixture.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Cut inside a character, as a field of a fixed size can be, and Latin-1,
    // as a file's name on Linux may be.
    const cut = "Pi \xc3";
    const cut_shown = "Pi \u{fffd}";
    const path = "/models/caf\xe9.gguf";
    const path_shown = "/models/caf\u{fffd}.gguf";

    var plan = fixture.plan;
    plan.device = cut;
    plan.model_path = path;
    plan.model_sha256 = cut;
    plan.arms = &.{.{
        .id = cut,
        .label = cut,
        .parser = .json_object,
        .fidelity = .summary,
        .metrics = .{ .prefill = cut, .decode = cut },
        .argv = &.{ path, "-m", path },
        .environment = &.{ "PATH=" ++ path, cut ++ "=secret" },
        .binary_sha256 = cut,
    }};
    var plan_out: std.Io.Writer.Allocating = .init(arena);
    try writePlan(&plan_out.writer, plan, &.{path});
    const planned = (try std.json.parseFromSliceLeaky(std.json.Value, arena, plan_out.written(), .{})).object;
    const engine = planned.get("engines").?.array.items[0].object;
    const metrics = engine.get("metrics").?.object;
    for ([_]?std.json.Value{
        planned.get("device"),  planned.get("model_sha256"), planned.get("baseline"),
        engine.get("id"),       engine.get("label"),         engine.get("binary_sha256"),
        metrics.get("prefill"), metrics.get("decode"),       planned.get("order").?.array.items[0].object.get("engine"),
    }) |value| try expectString(cut_shown, value);
    for ([_]?std.json.Value{
        planned.get("model_path"),           planned.get("manifest_sources").?.array.items[0],
        engine.get("argv").?.array.items[0], engine.get("argv").?.array.items[2],
    }) |value| try expectString(path_shown, value);
    try expectString("-m", engine.get("argv").?.array.items[1]);
    try expectString("PATH=" ++ path_shown, engine.get("environment").?.array.items[0]);
    try expectString(cut_shown ++ "=<redacted>", engine.get("environment").?.array.items[1]);

    var repetitions = [_]result_mod.Repetition{.{ .round = 1, .measured = true, .failure = .rejected, .reason = cut }};
    var arms = [_]result_mod.ArmResult{.{
        .id = cut,
        .label = cut,
        .fidelity = .summary,
        .repetitions = &repetitions,
        .metrics = .initFill(.{ .ratio_reason = cut }),
    }};
    var result_out: std.Io.Writer.Allocating = .init(arena);
    try writeResult(&result_out.writer, .{ .run_id = 1, .device = cut, .model_path = path, .model_sha256 = cut, .policy = .{}, .arms = &arms });
    const measured = (try std.json.parseFromSliceLeaky(std.json.Value, arena, result_out.written(), .{})).object;
    const arm = measured.get("engines").?.array.items[0].object;
    for ([_]?std.json.Value{
        measured.get("device"),         measured.get("model_sha256"),                                 measured.get("baseline"),
        arm.get("id"),                  arm.get("label"),                                             arm.get("prefill_ratio_reason"),
        arm.get("decode_ratio_reason"), arm.get("repetitions").?.array.items[0].object.get("reason"),
    }) |value| try expectString(cut_shown, value);
    try expectString(path_shown, measured.get("model_path"));
}

test "a character only a terminal acts on is escaped, and nothing else in the bytes changes" {
    const fixture = @import("fixture.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The first and last of them, their neighbours, and longer characters made
    // of the same bytes.
    const name = "~\x7f\u{80}\u{9b}2J\u{9f}\u{a0}\u{fff}\u{1f07f}\x1b\n";
    const escaped = "~\\u007f\\u0080\\u009b2J\\u009f\u{a0}\u{fff}\u{1f07f}\\u001b\\n";
    var plan = fixture.plan;
    plan.device = name;
    var plan_out: std.Io.Writer.Allocating = .init(arena);
    try writePlan(&plan_out.writer, plan, &fixture.sources);
    var result = fixture.result;
    result.device = name;
    var result_out: std.Io.Writer.Allocating = .init(arena);
    try writeResult(&result_out.writer, result);

    const Case = struct { text: []const u8, plain: []const u8 };
    for ([_]Case{
        .{ .text = plan_out.written(), .plain = @embedFile("../testdata/comparison-plan.json") },
        .{ .text = result_out.written(), .plain = @embedFile("../testdata/comparison-fixture-result.json") },
    }) |case| {
        try std.testing.expectEqualStrings(try std.mem.replaceOwned(u8, arena, case.plain, "test-device", escaped), case.text);
        const read = try std.json.parseFromSliceLeaky(struct { device: []const u8 }, arena, case.text, .{ .ignore_unknown_fields = true });
        try std.testing.expectEqualStrings(name, read.device);
    }
}
