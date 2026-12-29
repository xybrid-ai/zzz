//! `SUMMARY.md`: a readable report from the same result used by JSON and the
//! terminal. Formats recorded measurements without starting processes or
//! accessing the network.

const std = @import("std");
const bars = @import("recap_bars");
const proto = @import("proto");

const result_mod = @import("result.zig");
const table = @import("table.zig");
const tty = @import("../tty.zig");

/// What the receipt this report goes into does not hold in full, so that the
/// report does not send its reader there.
pub const Missing = struct { plan: bool = false, output: bool = false, result: bool = false };

pub fn write(out: *std.Io.Writer, result: result_mod.Result, missing: Missing) std.Io.Writer.Error!void {
    try out.writeAll("# Benchmark report\n\nDevice: ");
    try markdown(out, result.device);
    try out.writeAll("\n\nModel: ");
    try markdown(out, result.model_path);
    try out.print("\n\nRun: `{x}`. {d} measured repetitions per engine; statistic: {s}. ", .{
        result.run_id, result.policy.reps, result.policy.stat.label(),
    });
    try out.print("Warm-up: {s}. {d} threads, ", .{
        if (result.policy.warmup) "recorded and excluded" else "disabled",
        result.policy.threads,
    });
    if (result.policy.promptTokens()) |count| try out.print("{d} prompt tokens", .{count}) else try out.writeAll("a text prompt");
    try out.print(", {d} generated tokens.\n\n", .{result.policy.n_generate});
    try conditions(out, result);
    try out.print("Commands, environment and available file digests: {s}. ", .{
        if (missing.plan) "not saved" else "[plan.json](plan.json)",
    });
    try out.print("All repetitions, failures and observed device conditions: {s}. ", .{
        if (missing.result) "not saved" else "[result.json](result.json)",
    });
    try out.writeAll(if (missing.output)
        "Raw process output was not all saved.\n\n"
    else
        "Raw process output is retained in each engine directory.\n\n");
    try out.writeAll("| Engine | Metric | Tokens/s | Ratio to baseline | Measured | Range | Spread |\n" ++
        "|---|---|---:|---:|---:|---:|---:|\n");
    var complete: usize = 0;
    for (result.arms) |arm| {
        if (arm.complete) complete += 1;
        for (result_mod.phases) |phase| try metricRow(out, arm.label, phase, arm.metrics.get(phase));
    }
    try out.writeAll("\nSpread = (maximum − minimum) / mean × 100, over measured repetitions only. " ++
        "It describes observed variation, not a confidence interval or proof of a speed difference. " ++
        "One repetition cannot establish stability. Missing or failed repetitions suppress that engine's aggregate.\n\n");
    try failures(out, result);
    try diagnostics(out, result, missing);
    try out.print("## Recap\n\n{d}/{d} engines completed every measured repetition. ", .{ complete, result.arms.len });
    try out.writeAll("Review variability and matching workloads before interpreting ratios.\n\n");
    for (result_mod.phases) |phase| try chart(out, result, phase);
    try out.writeAll("Next: repeat inconclusive measurements under comparable device conditions. " ++
        "This report is a run receipt; it does not certify a publication benchmark.\n");
}

/// Which device conditions voided repetitions, and what could not be
/// judged. Silent for devices that are not judged.
fn conditions(out: *std.Io.Writer, result: result_mod.Result) !void {
    if (result.conditions != .linux) return;
    var firmware = false;
    var swap = false;
    for (result.arms) |arm| {
        for (arm.repetitions) |rep| {
            if (rep.telemetry.sawFirmware()) firmware = true;
            if (rep.telemetry.swap_samples > 0) swap = true;
        }
    }
    try out.writeAll("Device conditions: a repetition is void if ");
    if (firmware) try out.writeAll("the firmware reports throttling, under-voltage or a frequency cap at any point in it, if ");
    try out.writeAll("pages are swapped out while it runs, or if the probe reports nothing while it runs. ");
    if (!firmware) try out.writeAll("This device reported no firmware throttle state, so throttling was not judged. ");
    if (!swap) try out.writeAll("Swap traffic was not sampled. ");
    try out.writeAll("\n\n");
}

fn diagnostics(out: *std.Io.Writer, result: result_mod.Result, missing: Missing) !void {
    try out.writeAll("## Process and device conditions\n\n" ++
        "CPU time and memory faults cover the whole child process, including model loading and warm-up. " ++
        "CPU time sums all threads and can exceed elapsed wall time. These are not timings of an individual model phase. " ++
        "Frequency counters cover all processes on each CPU policy, within a window surrounding spawn and reap; " ++
        "counter reads add overhead. They do not prove throttling. Missing data stays unavailable.\n\n" ++
        "| Engine | Round | User CPU ms | System CPU ms | Minor faults | Major faults | Peak memory bytes |\n" ++
        "|---|---:|---:|---:|---:|---:|---:|\n");
    for (result.arms) |arm| {
        for (arm.repetitions) |rep| {
            if (!rep.measured) continue;
            try out.writeAll("| ");
            try markdown(out, arm.label);
            try out.print(" | {d} | ", .{rep.round});
            if (rep.metrics) |m| {
                if (m.flags & proto.ExecMetrics.flag_usage != 0) {
                    try out.print("{d:.2} | {d:.2} | {d} | {d} | {d} |\n", .{
                        @as(f64, @floatFromInt(m.user_ns)) / std.time.ns_per_ms,
                        @as(f64, @floatFromInt(m.system_ns)) / std.time.ns_per_ms,
                        m.minor_faults,
                        m.major_faults,
                        m.max_rss_bytes,
                    });
                    continue;
                }
            }
            try out.writeAll("unavailable | unavailable | unavailable | unavailable | unavailable |\n");
        }
    }
    try frequencyRows(out, result, missing);
}

fn frequencyRows(out: *std.Io.Writer, result: result_mod.Result, missing: Missing) !void {
    try out.print("\nFrequency residency (time-weighted clock per policy; raw counter deltas {s}):\n\n", .{
        if (missing.result) "not saved" else "in result.json",
    });
    for (result.arms) |arm| {
        for (arm.repetitions) |rep| {
            if (!rep.measured) continue;
            try out.writeAll("- ");
            try markdown(out, arm.label);
            try out.print(" round {d}: ", .{rep.round});
            const m = rep.metrics orelse {
                try out.writeAll("unavailable\n");
                continue;
            };
            if (m.flags & proto.ExecMetrics.flag_frequency == 0) {
                try out.writeAll("unavailable\n");
                continue;
            }
            for (m.policies[0..m.policy_count], 0..) |policy, i| {
                if (i > 0) try out.writeAll("; ");
                var ticks: f64 = 0;
                var weighted: f64 = 0;
                for (policy.bins[0..policy.count]) |bin| {
                    const count: f64 = @floatFromInt(bin.ticks);
                    ticks += count;
                    weighted += count * @as(f64, @floatFromInt(bin.khz));
                }
                try out.print("policy {d}: ", .{policy.id});
                if (ticks > 0) try out.print("{d:.0} MHz", .{weighted / ticks / 1000}) else try out.writeAll("no counter advance");
            }
            try out.writeByte('\n');
        }
    }
    try out.writeByte('\n');
}

/// A phase by the name readers of benchmark reports know it by.
fn title(phase: result_mod.Phase) []const u8 {
    return switch (phase) {
        .prefill => "Prompt processing",
        .decode => "Generation",
    };
}

fn metricRow(out: *std.Io.Writer, label: []const u8, phase: result_mod.Phase, metric: result_mod.Metric) !void {
    try out.writeAll("| ");
    try markdown(out, label);
    try out.print(" | {s} | ", .{title(phase)});
    if (metric.tps) |value| try out.print("{d:.2}", .{value}) else try out.writeAll("—");
    try out.writeAll(" | ");
    if (metric.ratio) |value| {
        try out.print("{d:.3}×", .{value});
    } else if (metric.ratio_reason) |why| {
        try markdown(out, why);
    } else try out.writeAll("—");
    if (metric.stats) |s| {
        try out.print(" | {d} | {d:.2}–{d:.2} | ", .{ s.count, s.min, s.max });
        if (s.spread_pct) |spread| try out.print("{d:.2}%", .{spread}) else try out.writeAll("unknown");
        try out.writeAll(" |\n");
    } else try out.writeAll(" | — | — | unavailable |\n");
}

fn failures(out: *std.Io.Writer, result: result_mod.Result) !void {
    for (result.arms) |arm| {
        for (arm.repetitions) |rep| {
            if (rep.failure == .none) continue;
            try out.writeAll("- ");
            try markdown(out, arm.label);
            if (rep.failure == .not_run) {
                try out.writeByte(' ');
                try table.writeNotRun(out, arm.notRun());
                try out.writeAll(".\n");
                break;
            }
            try out.print(" {s} {d}: {s}; reason ", .{
                if (rep.measured) "round" else "warm-up", rep.round, rep.failure.label(),
            });
            try markdown(out, rep.reason);
            if (rep.failure != .transport) try out.print("; exit {d}", .{rep.exit_code});
            try out.writeAll(".\n");
        }
    }
    try out.writeByte('\n');
}

fn chart(out: *std.Io.Writer, result: result_mod.Result, phase: result_mod.Phase) !void {
    var maximum: f64 = 0;
    for (result.arms) |arm| {
        if (arm.metrics.get(phase).tps) |rate| maximum = @max(maximum, rate);
    }
    if (maximum <= 0) return;
    try out.print("{s} (raw tokens/s, see ratio column for comparability):\n\n```text\n", .{title(phase)});
    for (result.arms) |arm| {
        const rate = arm.metrics.get(phase).tps orelse continue;
        // Manifest IDs are restricted ASCII; labels can contain Markdown fences.
        try out.print("{s: <20} ", .{arm.id});
        try bars.renderBar(out, rate / maximum, 22);
        try out.print("  {d:.2}\n", .{rate});
    }
    try out.writeAll("```\n\n");
}

fn markdown(out: *std.Io.Writer, text: []const u8) !void {
    var pieces: tty.Utf8Pieces = .{ .rest = text };
    while (pieces.next()) |piece| for (piece) |byte| switch (byte) {
        0...31, 127 => try out.writeByte(' '),
        '&' => try out.writeAll("&amp;"),
        '<' => try out.writeAll("&lt;"),
        '>' => try out.writeAll("&gt;"),
        '|', '\\', '`', '*', '_', '[', ']', '#', '!' => {
            try out.writeByte('\\');
            try out.writeByte(byte);
        },
        else => try out.writeByte(byte),
    };
}

test "a Linux run's report says what voids a repetition and what it could not judge" {
    var reps = [_]result_mod.Repetition{.{
        .round = 1,
        .measured = true,
        .failure = .conditions,
        .reason = "pages swapped out",
        .telemetry = .{ .swap_samples = 4, .swapped_out = true },
    }};
    var arms = [_]result_mod.ArmResult{.{ .id = "zzz", .label = "zzz", .fidelity = .summary, .repetitions = &reps }};
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, .{ .run_id = 1, .device = "pi", .model_path = "m", .model_sha256 = "", .policy = .{}, .conditions = .linux, .arms = &arms }, .{});
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "no firmware throttle state") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "round 1: conditions; reason pages swapped out") != null);

    var android = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer android.deinit();
    try write(&android.writer, .{ .run_id = 1, .device = "phone", .model_path = "m", .model_sha256 = "", .policy = .{}, .arms = &arms }, .{});
    try std.testing.expect(std.mem.indexOf(u8, android.written(), "Device conditions") == null);
}

test "a throttle state seen only as a run started is one the report and the JSON know of" {
    var reps = [_]result_mod.Repetition{.{
        .round = 1,
        .measured = true,
        .failure = .conditions,
        .reason = "firmware reported throttled",
        .telemetry = .{ .firmware_now = proto.firmware_throttled, .firmware_since_boot_before = 0x4 },
    }};
    var arms = [_]result_mod.ArmResult{.{ .id = "zzz", .label = "zzz", .fidelity = .summary, .repetitions = &reps }};
    const result: result_mod.Result = .{ .run_id = 1, .device = "pi", .model_path = "m", .model_sha256 = "", .policy = .{}, .conditions = .linux, .arms = &arms };
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, result, .{});
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "a repetition is void if the firmware reports throttling") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "throttling was not judged") == null);

    out.clearRetainingCapacity();
    try @import("json.zig").writeResult(&out.writer, result);
    const document = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.written(), .{});
    defer document.deinit();
    const rep = document.value.object.get("engines").?.array.items[0].object.get("repetitions").?.array.items[0].object;
    const firmware = rep.get("telemetry").?.object.get("firmware").?.object;
    try std.testing.expectEqual(0, firmware.get("samples").?.integer);
    try std.testing.expectEqualStrings("0x4", firmware.get("throttle_now").?.string);
    // No frame of the run itself says what the bits were after it.
    const since_boot = firmware.get("since_boot").?.array.items;
    try std.testing.expectEqualStrings("0x4", since_boot[0].string);
    try std.testing.expectEqual(.null, since_boot[1]);
}

test "report escapes metadata and preserves failed results without invented rates" {
    var arms = [_]result_mod.ArmResult{.{ .id = "zzz", .label = "bad|<script>\n```", .fidelity = .summary, .repetitions = &.{} }};
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, .{ .run_id = 1, .device = "phone", .model_path = "model", .model_sha256 = "", .policy = .{}, .arms = &arms }, .{});
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "bad\\|&lt;script&gt;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "0/1 engines completed") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "unavailable") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "```text") == null);
}

test "a report is valid UTF-8 whatever the names in it are" {
    const cut = "Pi \xc3";
    var reps = [_]result_mod.Repetition{.{ .round = 1, .measured = true, .failure = .rejected, .reason = cut }};
    var arms = [_]result_mod.ArmResult{.{
        .id = "other",
        .label = cut ++ "|\xff",
        .fidelity = .summary,
        .repetitions = &reps,
        .metrics = .initFill(.{ .ratio_reason = cut }),
    }};
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, .{ .run_id = 1, .device = cut, .model_path = "/models/caf\xe9_1.gguf", .model_sha256 = "", .policy = .{}, .arms = &arms }, .{});
    try std.testing.expect(std.unicode.utf8ValidateSlice(out.written()));
    for ([_][]const u8{
        "Device: Pi \u{fffd}\n",
        "Model: /models/caf\u{fffd}\\_1.gguf\n",
        "| Pi \u{fffd}\\|\u{fffd} | Prompt processing | — | Pi \u{fffd} |",
        "round 1: rejected; reason Pi \u{fffd};",
    }) |line| try std.testing.expect(std.mem.indexOf(u8, out.written(), line) != null);
}

test "a report is byte for byte what it has been" {
    const fixture = @import("fixture.zig");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, fixture.result, .{});
    try std.testing.expectEqualStrings(@embedFile("../testdata/comparison-summary.md"), out.written());
}

test "a report of a comparison cut short says what ended it, and what each engine did not run in one line" {
    const fixture = @import("fixture.zig");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, fixture.cut_short, .{});
    try std.testing.expect(std.mem.indexOf(u8, out.written(),
        \\
        \\- zzz rounds 1 to 2: not run.
        \\- llama.cpp warm-up 0: transport; reason ClientDeadline.
        \\- llama.cpp rounds 1 to 2: not run.
        \\- Other \| engine warm-up and rounds 1 to 2: not run.
        \\
        \\
    ) != null);
}

test "a report of a text prompt does not give a prompt length that was not used" {
    const fixture = @import("fixture.zig");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var result = fixture.result;
    result.policy.prompt_kind = .text;
    try write(&out.writer, result, .{});
    const expected = try std.mem.replaceOwned(u8, std.testing.allocator, @embedFile("../testdata/comparison-summary.md"), " 128 prompt tokens,", " a text prompt,");
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "a report does not send its reader to what was not saved" {
    const fixture = @import("fixture.zig");
    const whole = @embedFile("../testdata/comparison-summary.md");
    const Case = struct { missing: Missing, replaced: []const [2][]const u8 };
    for ([_]Case{
        .{ .missing = .{ .plan = true }, .replaced = &.{.{ "digests: [plan.json](plan.json).", "digests: not saved." }} },
        .{ .missing = .{ .output = true }, .replaced = &.{.{ "output is retained in each engine directory.", "output was not all saved." }} },
        .{ .missing = .{ .result = true }, .replaced = &.{
            .{ "conditions: [result.json](result.json).", "conditions: not saved." },
            .{ "counter deltas in result.json", "counter deltas not saved" },
        } },
    }) |case| {
        var expected = try std.testing.allocator.dupe(u8, whole);
        defer std.testing.allocator.free(expected);
        for (case.replaced) |pair| {
            const next = try std.mem.replaceOwned(u8, std.testing.allocator, expected, pair[0], pair[1]);
            std.testing.allocator.free(expected);
            expected = next;
        }
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try write(&out.writer, fixture.result, case.missing);
        try std.testing.expectEqualStrings(expected, out.written());
    }
}
