//! The table a comparison prints on the terminal.
//!
//! A device name, a model path, an engine's label or the probe's reason for a
//! failure is written by whoever supplied it. Like every screen, the table
//! filters such text and never prints it raw.

const std = @import("std");
const tui = @import("tuiz");

const result_mod = @import("result.zig");
const tty = @import("../tty.zig");

/// `result` as a table. It has a rate or a ratio only where the JSON has one.
pub fn write(writer: *std.Io.Writer, result: result_mod.Result) std.Io.Writer.Error!void {
    try writer.writeAll("device   ");
    try tui.sanitize.write(writer, result.device);
    try writer.writeAll("\nmodel    ");
    try tui.sanitize.write(writer, result.model_path);
    if (result.model_sha256.len > 0) {
        try writer.writeAll("\nsha256   ");
        try tui.sanitize.write(writer, result.model_sha256);
    }
    try writer.print(
        "\npolicy   {d} reps ({s}), warm-up {s}, {d} threads, ",
        .{
            result.policy.reps,
            result.policy.stat.label(),
            if (result.policy.warmup) "excluded" else "off",
            result.policy.threads,
        },
    );
    try writeWorkload(writer, result.policy.promptTokens(), result.policy.n_generate);
    try writer.writeAll("\n\n");
    try writer.writeAll("engine           prefill tok/s   decode tok/s   vs baseline\n");
    for (result.arms) |arm| {
        try writeColumn(writer, arm.label, 16);
        for (result_mod.phases) |phase| {
            try writeRate(writer, arm.metrics.get(phase).tps);
            try writer.writeAll("   ");
        }
        if (arm.metrics.get(.prefill).ratio) |prefill| {
            try writer.print("{d:.2}x pf / ", .{prefill});
        } else {
            try writer.writeAll("—      / ");
        }
        if (arm.metrics.get(.decode).ratio) |decode| {
            try writer.print("{d:.2}x dec\n", .{decode});
        } else {
            try writer.writeAll("—      dec\n");
        }
        for (result_mod.phases) |phase| {
            const reason = arm.metrics.get(phase).ratio_reason orelse continue;
            try writer.print("  {s} ratio withheld (", .{@tagName(phase)});
            try tui.sanitize.write(writer, reason);
            try writer.writeAll(")\n");
        }
        for (result_mod.phases) |phase| {
            if (arm.metrics.get(phase).stats) |stats| try writeSpread(writer, phase, stats);
        }
    }

    var reported_header = false;
    for (result.arms) |arm| {
        for (arm.repetitions) |repetition| {
            if (repetition.failure == .none) continue;
            if (!reported_header) {
                try writer.writeAll("\nfailures\n");
                reported_header = true;
            }
            try writer.writeAll("  ");
            try writeColumn(writer, arm.id, 10);
            if (repetition.failure == .not_run) {
                try writeNotRun(writer, arm.notRun());
                try writer.writeByte('\n');
                break;
            }
            try writer.print("{s} {d}: {s} (", .{
                if (repetition.round == 0) "warm-up" else "round",
                repetition.round,
                repetition.failure.label(),
            });
            try tui.sanitize.write(writer, repetition.reason);
            // A lost probe does not say how the engine ended, or if it has.
            if (repetition.failure != .transport) try writer.print(", exit {d}", .{repetition.exit_code});
            try writer.writeAll(")\n");
        }
    }
}

/// `rounds 2 to 3: not run`, for the repetitions `ArmResult.notRun` gives, at
/// least one. In one line, so that they do not bury what ended the comparison.
pub fn writeNotRun(writer: *std.Io.Writer, left: []const result_mod.Repetition) std.Io.Writer.Error!void {
    const last = left[left.len - 1].round;
    if (left[0].round == 0) try writer.writeAll(if (last == 0) "warm-up" else "warm-up and ");
    const first = @max(left[0].round, 1);
    if (first == last) try writer.print("round {d}", .{last});
    if (first < last) try writer.print("rounds {d} to {d}", .{ first, last });
    try writer.writeAll(": not run");
}

/// The tokens each engine was asked to process and then to generate, by the
/// short names `llama-bench` has for them. `n_prompt` is null for text.
pub fn writeWorkload(writer: *std.Io.Writer, n_prompt: ?u32, n_generate: u32) std.Io.Writer.Error!void {
    if (n_prompt) |count| try writer.print("pp{d}/", .{count}) else try writer.writeAll("text prompt, ");
    try writer.print("tg{d}", .{n_generate});
}

/// One line on how far the measured repetitions of `phase` lie apart.
pub fn writeSpread(writer: *std.Io.Writer, phase: result_mod.Phase, stats: result_mod.Stats) std.Io.Writer.Error!void {
    try writer.print("  {s}: {d} measured, range {d:.2}–{d:.2} tok/s; spread ", .{
        @tagName(phase), stats.count, stats.min, stats.max,
    });
    if (stats.spread_pct) |spread| {
        try writer.print("{d:.2}% of mean\n", .{spread});
    } else {
        try writer.writeAll("unknown (one repetition)\n");
    }
}

/// `text` cut to `cells`, in a column one cell wider.
fn writeColumn(writer: *std.Io.Writer, text: []const u8, cells: usize) std.Io.Writer.Error!void {
    var buf: [128]u8 = undefined;
    try writer.print("{f}", .{tty.column(tty.fitted(&buf, text, cells), cells + 1)});
}

fn writeRate(writer: *std.Io.Writer, value: ?f64) std.Io.Writer.Error!void {
    if (value) |number| {
        try writer.print("{d: >13.2}", .{number});
    } else {
        // The arm lost a repetition, or none of them carried this rate.
        try writer.writeAll("            —");
    }
}

test "a table is byte for byte what it has been" {
    const fixture = @import("fixture.zig");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, fixture.result);
    try std.testing.expectEqualStrings(@embedFile("../testdata/comparison-table.txt"), out.written());
}

test "a comparison cut short says what ended it, and what each engine did not run in one line" {
    const fixture = @import("fixture.zig");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, fixture.cut_short);
    try std.testing.expectStringEndsWith(out.written(),
        \\
        \\failures
        \\  zzz        rounds 1 to 2: not run
        \\  llamacpp   warm-up 0: transport (ClientDeadline)
        \\  llamacpp   rounds 1 to 2: not run
        \\  other      warm-up and rounds 1 to 2: not run
        \\
    );
}

test "the rounds that were not run are named from the first to the last" {
    var repetitions: [4]result_mod.Repetition = undefined;
    for (&repetitions, 0..) |*repetition, round| repetition.* = .{ .round = @intCast(round), .measured = round > 0, .failure = .not_run };
    const Case = struct { from: usize, to: usize, line: []const u8 };
    for ([_]Case{
        .{ .from = 0, .to = 0, .line = "warm-up: not run" },
        .{ .from = 0, .to = 1, .line = "warm-up and round 1: not run" },
        .{ .from = 0, .to = 3, .line = "warm-up and rounds 1 to 3: not run" },
        .{ .from = 1, .to = 1, .line = "round 1: not run" },
        .{ .from = 2, .to = 3, .line = "rounds 2 to 3: not run" },
        .{ .from = 3, .to = 3, .line = "round 3: not run" },
    }) |case| {
        var buf: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try writeNotRun(&writer, repetitions[case.from .. case.to + 1]);
        try std.testing.expectEqualStrings(case.line, writer.buffered());
    }
}

test "a table of a text prompt does not give a prompt length that was not used" {
    const fixture = @import("fixture.zig");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var result = fixture.result;
    result.policy.prompt_kind = .text;
    try write(&out.writer, result);
    const expected = try std.mem.replaceOwned(u8, std.testing.allocator, @embedFile("../testdata/comparison-table.txt"), "pp128/tg32", "text prompt, tg32");
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "text zzzbench did not write cannot drive the terminal from the table" {
    // Clears the screen, then writes the clipboard.
    const hostile = "x\x1b[2J\x1b]52;c;cGFzcw==\x07";
    var repetitions = [_]result_mod.Repetition{
        .{ .round = 1, .measured = true, .failure = .rejected, .reason = hostile },
    };
    var arms = [_]result_mod.ArmResult{.{
        .id = hostile,
        .label = hostile,
        .fidelity = .summary,
        .repetitions = &repetitions,
        .metrics = .initFill(.{ .ratio_reason = hostile }),
    }};
    const plain: result_mod.Result = .{
        .run_id = 1,
        .device = "test-device",
        .model_path = "/tmp/model.gguf",
        .model_sha256 = "deadbeef",
        .policy = .{},
        .arms = &arms,
    };
    for ([_][]const u8{ "device", "model_path", "model_sha256", "" }) |hostile_field| {
        errdefer std.debug.print("with the escape in '{s}'\n", .{hostile_field});
        var result = plain;
        inline for (.{ "device", "model_path", "model_sha256" }) |name| {
            if (std.mem.eql(u8, name, hostile_field)) @field(result, name) = hostile;
        }
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try write(&out.writer, result);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "rejected (x?[2J?]52;c;cGFzcw==?, exit 0)") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "prefill ratio withheld (x?[2J?]52;c;cGFzcw==?)") != null);
        try std.testing.expect(std.mem.indexOfAny(u8, out.written(), "\x1b\x07") == null);
    }
}

test "a label with an escape in it takes the cells of what is shown for it" {
    var buf: [128]u8 = undefined;
    const Case = struct { label: []const u8, column: []const u8 };
    for ([_]Case{
        .{ .label = "llama.cpp", .column = "llama.cpp        " },
        // The terminal shows a `?` for the escape and then all that follows it.
        .{ .label = "a\x1b[31mb", .column = "a?[31mb          " },
        .{ .label = "\x1b[31m\x1b[1m\x1b[4mllama.cpp", .column = "?[31m?[1m?[4mlla " },
    }) |case| {
        var writer: std.Io.Writer = .fixed(&buf);
        try writeColumn(&writer, case.label, 16);
        try std.testing.expectEqualStrings(case.column, writer.buffered());
    }
}
