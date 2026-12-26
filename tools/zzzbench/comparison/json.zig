//! `result.json` and `plan.json`. Stored receipts and scripts read these keys
//! in this order, so neither changes without them.

const std = @import("std");
const proto = @import("proto");

const exec_client = @import("../exec_client.zig");
const plan_mod = @import("plan.zig");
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

/// Passes JSON on to `out` with DEL and U+0080 to U+009F as `\u` escapes: a
/// terminal may act on them, and `std.json` leaves them as they are. JSON has
/// them only inside strings, where a reader takes the escape for the character.
///
/// Unbuffered, so each write arrives whole, and `std.json` never ends one
/// inside a character: it breaks a string only at the ASCII it escapes.
const ControlEscaper = struct {
    interface: std.Io.Writer = .{
        .vtable = &.{ .drain = drain, .rebase = std.Io.Writer.failingRebase },
        .buffer = &.{},
    },
    out: *std.Io.Writer,

    fn drain(interface: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *ControlEscaper = @alignCast(@fieldParentPtr("interface", interface));
        for (data[0 .. data.len - 1]) |text| try self.pass(text);
        for (0..splat) |_| try self.pass(data[data.len - 1]);
        return std.Io.Writer.countSplat(data, splat);
    }

    fn pass(self: *ControlEscaper, text: []const u8) std.Io.Writer.Error!void {
        var passed: usize = 0;
        for (text, 0..) |byte, index| {
            const start = switch (byte) {
                0x7f => index,
                // In UTF-8, 0xC2 and then the code point itself.
                0x80...0x9f => if (index > 0 and text[index - 1] == 0xc2) index - 1 else continue,
                else => continue,
            };
            try self.out.writeAll(text[passed..start]);
            try self.out.print("\\u{x:0>4}", .{byte});
            passed = index + 1;
        }
        try self.out.writeAll(text[passed..]);
    }
};

/// The `result.json` schema, shared by the receipt on disk and by
/// `zzzbench compare --json`. One schema, so a scripted consumer and a
/// stored receipt never drift apart.
pub fn writeResult(writer: *std.Io.Writer, result: result_mod.Result) std.Io.Writer.Error!void {
    var escaper: ControlEscaper = .{ .out = writer };
    var json: std.json.Stringify = .{ .writer = &escaper.interface, .options = .{ .whitespace = .indent_2 } };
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
    try json.write(result.policy);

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
        // `prefill_tps`, `decode_tps`, `prefill_ratio` and so on.
        inline for (.{ "tps", "ratio", "ratio_reason", "stats" }) |field| {
            inline for (result_mod.phases) |phase| {
                try json.objectField(@tagName(phase) ++ "_" ++ field);
                try json.write(@field(arm.metrics.get(phase), field));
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

/// The `plan.json` of a receipt. `sources` name the manifest each arm came
/// from, in the plan's order.
pub fn writePlan(
    writer: *std.Io.Writer,
    plan: plan_mod.Plan,
    sources: []const []const u8,
) std.Io.Writer.Error!void {
    var escaper: ControlEscaper = .{ .out = writer };
    var json: std.json.Stringify = .{ .writer = &escaper.interface, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try json.objectField("run_id");
    try json.write(plan.run_id);
    try json.objectField("device");
    try json.write(plan.device);
    try json.objectField("model_path");
    try json.write(plan.model_path);
    try json.objectField("model_sha256");
    try json.write(plan.model_sha256);
    try json.objectField("policy");
    try json.write(plan.policy);
    // Which device conditions void a repetition: part of the
    // experiment, so committed before anything runs.
    try json.objectField("conditions");
    try json.write(plan.conditions.label());
    try json.objectField("manifest_sources");
    try json.write(sources);
    try json.objectField("baseline");
    try json.write(plan.arms[0].id);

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
            try json.write(plan.arms[index].id);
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
        try json.write(arm.id);
        try json.objectField("label");
        try json.write(arm.label);
        try json.objectField("parser");
        try json.write(arm.parser.label());
        try json.objectField("fidelity");
        try json.write(@tagName(arm.fidelity));
        try json.objectField("argv");
        try json.write(arm.argv);
        try json.objectField("environment");
        try json.beginArray();
        var redacted_buf: [256]u8 = undefined;
        for (arm.environment) |entry| try json.write(redact(entry, &redacted_buf));
        try json.endArray();
        // A `json-object` adapter's numbers are only re-derivable
        // from the raw bytes if the receipt also says which fields
        // were read as prefill and decode.
        try json.objectField("metrics");
        try json.beginObject();
        try json.objectField("prefill");
        try json.write(arm.metrics.prefill);
        try json.objectField("decode");
        try json.write(arm.metrics.decode);
        try json.endObject();
        // What produced the numbers, when this host can tell. An
        // engine rebuilt after the run would otherwise leave the
        // receipt naming a path and nothing else.
        try json.objectField("binary_sha256");
        try json.write(arm.binary_sha256);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try writer.writeByte('\n');
}

/// A Raspberry Pi firmware's view of the run, or null where no frame
/// carried one. Bits are `proto.firmware_*`, written as hex.
fn writeFirmware(json: *std.json.Stringify, seen: exec_client.Telemetry) std.Io.Writer.Error!void {
    try json.objectField("firmware");
    if (seen.firmware_samples == 0 and !seen.firmware_unreadable and !seen.firmware_read_failed) return json.write(null);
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
        try json.print("\"0x{x}\"", .{seen.firmware_since_boot_after});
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

/// Decide by key name, and default to hiding: an adapter's environment
/// is operator-supplied, a token pasted into a review is not
/// recoverable, and the set of names a credential can hide behind is
/// open-ended. The plan has `KEY=<redacted>` for anything not on
/// `value_safe_environment`, so which variables were set stays
/// auditable while their values do not leak.
///
/// Returns the entry to write. `out` holds the rewritten form when the
/// value is redacted; it must outlive the returned slice.
fn redact(entry: []const u8, out: []u8) []const u8 {
    const equals = std.mem.indexOfScalar(u8, entry, '=') orelse return redacted;
    const key = entry[0..equals];
    for (value_safe_environment) |safe| {
        // Exact, not case-insensitive: Unix environment names are
        // case-sensitive, so `path` and `PATH` are different variables
        // and a credential parked in the former must not inherit the
        // latter's exemption.
        if (std.mem.eql(u8, key, safe)) return entry;
    }
    return std.fmt.bufPrint(out, "{s}={s}", .{ key, redacted }) catch redacted;
}

test "secret-looking environment entries are redacted, ordinary ones are not" {
    var buf: [256]u8 = undefined;
    // Paths and tuning knobs are part of the measurement.
    try std.testing.expectEqualStrings(
        "LD_LIBRARY_PATH=/data/local/tmp/lib",
        redact("LD_LIBRARY_PATH=/data/local/tmp/lib", &buf),
    );
    try std.testing.expectEqualStrings(
        "OMP_NUM_THREADS=8",
        redact("OMP_NUM_THREADS=8", &buf),
    );
    // Anything else keeps its name and loses its value — including the
    // credential names no denylist would have thought of.
    try std.testing.expectEqualStrings("HF_TOKEN=<redacted>", redact("HF_TOKEN=hf_secret", &buf));
    try std.testing.expectEqualStrings("GITHUB_PAT=<redacted>", redact("GITHUB_PAT=ghp_x", &buf));
    try std.testing.expectEqualStrings("NGC_CLI_ORG=<redacted>", redact("NGC_CLI_ORG=acme", &buf));
    // A different variable that merely looks like an allowlisted one.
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
