//! The single title row: `zzzbench · device / soc / model` on the left, a
//! status chip and the run clock on the right. Only the right side follows the
//! run; what is running on what keeps its colours whatever the run does.

const std = @import("std");
const proto = @import("proto");
const tui = @import("tuiz");

const engine_mod = @import("../engine.zig");
const run_policy = @import("../run_policy.zig");
const theme = @import("theme.zig");
const UiState = @import("state.zig").UiState;

pub fn render(
    canvas: *tui.Canvas,
    hello: *const proto.Hello,
    engine: engine_mod.Engine,
    policy: ?run_policy.Shown,
    ui: *UiState,
    content_w: usize,
) !void {
    var line_buf: [tui.scratch_len]u8 = undefined;
    var lw: std.Io.Writer = .fixed(&line_buf);

    const device = proto.Hello.nameSlice(&hello.device_name);
    const soc = proto.Hello.nameSlice(&hello.soc_name);

    try lw.print("{s} {s}", .{ theme.margin_pad, theme.bold });
    try writeWordmark(&lw);
    try lw.writeAll(theme.reset);
    if (device.len > 0) try writeSegment(&lw, "·", theme.sub, device);
    if (soc.len > 0) try writeSegment(&lw, "/", theme.sub, soc);
    if (engine.model.len > 0) try writeSegment(&lw, "/", theme.accent, engine.model);
    try lw.writeAll(theme.reset);

    var st_buf: [96]u8 = undefined;
    var sw: std.Io.Writer = .fixed(&st_buf);
    try writeStatusChip(&sw, engine, ui);
    const chip = sw.buffered();
    try writeClock(&sw, engine, ui);

    const st = sw.buffered();
    const right_edge = theme.margin + content_w;

    // Left out when it does not fit beside the status. The buffer also holds
    // the colours, about 19 bytes each.
    var policy_buf: [160]u8 = undefined;
    var pw: std.Io.Writer = .fixed(&policy_buf);
    if (policy) |p| {
        try pw.print(" {s}· {s}", .{ theme.sep, theme.faint });
        try run_policy.writeSummary(&pw, p);
        try pw.writeAll(theme.reset);
    }
    const policy_text = pw.buffered();
    if (policy_text.len > 0 and
        tui.cell.width(lw.buffered()) + tui.cell.width(policy_text) + tui.cell.width(st) < right_edge)
    {
        try lw.writeAll(policy_text);
    }
    try writeRow(canvas, lw.buffered(), st, chip, content_w);
}

/// One title row: `names`, and `status` against the right edge. When they do
/// not both fit, only `brief`, the part of the status that is said nowhere
/// else, is kept, and then the end of the names is cut to make room for it.
fn writeRow(canvas: *tui.Canvas, names: []const u8, status: []const u8, brief: []const u8, content_w: usize) !void {
    const right_edge = theme.margin + content_w;
    const both_fit = tui.cell.width(names) + tui.cell.width(status) < right_edge;
    const shown = if (both_fit) status else brief;
    const shown_x = right_edge - tui.cell.width(shown);
    const kept = tui.cell.truncate(names, shown_x - 1);

    var line_buf: [2 * tui.scratch_len]u8 = undefined;
    var lw: std.Io.Writer = .fixed(&line_buf);
    try lw.writeAll(kept);
    if (kept.len < names.len) try lw.writeAll(theme.reset);
    try tui.cell.padTo(&lw, shown_x);
    try lw.writeAll(shown);
    try canvas.row(lw.buffered());
}

/// Whether the devices in a race are running the same model. `unknown` until
/// every probe has sent its `Hello`.
pub const ModelAgreement = enum { unknown, same, differ };

/// The race variant: `zzzbench · 3 devices / model`, and on the right whether
/// the devices run the same model, which each probe's `Hello` tells. It claims
/// nothing about the prompt: a probe does not say what it was given.
///
/// `shown` is how many of the `devices` have a column; the bar says when that
/// is not all of them. Each column carries its own status chip.
pub fn renderRace(
    canvas: *tui.Canvas,
    devices: usize,
    shown: usize,
    model: []const u8,
    agreement: ModelAgreement,
    content_w: usize,
) !void {
    var line_buf: [tui.scratch_len]u8 = undefined;
    var lw: std.Io.Writer = .fixed(&line_buf);

    try lw.print("{s} {s}", .{ theme.margin_pad, theme.bold });
    try writeWordmark(&lw);
    try lw.writeAll(theme.reset);
    try lw.print(" {s}·{s} {d} devices", .{ theme.sep, theme.sub, devices });
    if (shown < devices) try lw.print("{s} ({d} shown){s}", .{ theme.orange, shown, theme.sub });
    if (model.len > 0) try writeSegment(&lw, "/", theme.accent, model);
    try lw.writeAll(theme.reset);

    const colour = if (agreement == .differ) theme.orange else theme.label;
    const brief: []const u8 = switch (agreement) {
        .same => "same model",
        .differ => "models differ",
        .unknown => "",
    };
    var brief_buf: [96]u8 = undefined;
    var st_buf: [96]u8 = undefined;
    try writeRow(
        canvas,
        lw.buffered(),
        try std.fmt.bufPrint(&st_buf, "{s}{s}{s}avg tok/s{s}", .{ colour, brief, if (brief.len > 0) " · " else "", theme.reset }),
        try std.fmt.bufPrint(&brief_buf, "{s}{s}{s}", .{ colour, brief, theme.reset }),
        content_w,
    );
}

/// `zzzbench` with its three `z`s in the icon's colours, as every full screen
/// opens. It is text because block art of the icon needs about eleven rows to
/// be legible.
pub fn writeWordmark(lw: anytype) !void {
    for (theme.logo) |colour| try lw.print("{s}z", .{colour});
    try lw.print("{s}bench", .{theme.accent});
}

/// ` <sep> <text>` — one probe-supplied field of the title bar.
fn writeSegment(lw: anytype, sep_glyph: []const u8, text_color: []const u8, text: []const u8) !void {
    try lw.print(" {s}{s} {s}", .{ theme.sep, sep_glyph, text_color });
    try tui.sanitize.write(lw, text);
}

/// `● prefill` or `● decoding` while a run is live, `✓ complete` or
/// `✗ no result` once it has ended, and `○ idle` before any. `○ reconnecting`
/// replaces them all while the primary probe is down, since the readings
/// beside it are then old.
fn writeStatusChip(lw: anytype, engine: engine_mod.Engine, ui: *UiState) !void {
    if (ui.isDisconnected()) {
        try lw.print("{s}○ reconnecting{s}", .{ theme.red, theme.reset });
        return;
    }
    switch (engine.progress.state()) {
        .running => try lw.print("{s}● {s}{s}", .{ theme.green, engine.progress.activityLabel(), theme.reset }),
        .complete => try lw.print("{s}✓ complete{s}", .{ theme.green, theme.reset }),
        .failed => try lw.print("{s}✗ no result{s}", .{ theme.red, theme.reset }),
        .never_ran => try lw.print("{s}○ idle{s}", .{ theme.faint, theme.reset }),
    }
}

/// How long the run has taken or is taking, by the engine's own count of its
/// decode time, or `monitoring` before there is a duration to show.
fn writeClock(lw: anytype, engine: engine_mod.Engine, ui: *UiState) !void {
    if (ui.isDisconnected()) return;
    switch (engine.progress.state()) {
        .never_ran => try lw.print("   {s}monitoring{s}", .{ theme.label, theme.reset }),
        .failed => if (engine.progress.elapsed_ns == 0) {
            try lw.print("   {s}monitoring{s}", .{ theme.label, theme.reset });
        } else {
            try lw.print("   {s}{d:.1} s{s}", .{ theme.label, engine.progress.elapsedSeconds(), theme.reset });
        },
        .running, .complete => try lw.print("   {s}{d:.1} s{s}", .{
            theme.label,
            engine.progress.elapsedSeconds(),
            theme.reset,
        }),
    }
}

fn chipFor(buf: []u8, progress: engine_mod.Progress, ui: *UiState) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var engine = engine_mod.Engine{ .name = "zzz", .tok_s = 12 };
    engine.progress = progress;
    try writeStatusChip(&w, engine, &ui.*);
    return w.buffered();
}

test "the status chip reports reconnecting over any run state" {
    var ui = UiState{};
    ui.setStatus("probe disconnected");
    var buf: [128]u8 = undefined;
    const chip = try chipFor(&buf, .{ .have_report = true, .phase = engine_mod.phase_decode }, &ui);
    try std.testing.expect(std.mem.indexOf(u8, chip, "reconnecting") != null);
}

test "the status chip distinguishes prefill from decode" {
    var ui = UiState{};
    var buf: [128]u8 = undefined;
    const prefill = try chipFor(&buf, .{ .have_report = true, .phase = engine_mod.phase_prefill }, &ui);
    try std.testing.expect(std.mem.indexOf(u8, prefill, "prefill") != null);

    var buf2: [128]u8 = undefined;
    const decode = try chipFor(&buf2, .{ .have_report = true, .phase = engine_mod.phase_decode }, &ui);
    try std.testing.expect(std.mem.indexOf(u8, decode, "decoding") != null);
}

test "a finished run is complete, not idle" {
    var ui = UiState{};
    var buf: [128]u8 = undefined;
    const done = try chipFor(&buf, .{
        .have_report = true,
        .phase = engine_mod.phase_done,
        // A rate with no tokens behind it reads as a failed run.
        .token_index = 32,
        .decode_tok_s = 59.44,
    }, &ui);
    try std.testing.expect(std.mem.indexOf(u8, done, "✓ complete") != null);
    try std.testing.expect(std.mem.indexOf(u8, done, "idle") == null);

    var buf2: [128]u8 = undefined;
    const fresh = try chipFor(&buf2, .{}, &ui);
    try std.testing.expect(std.mem.indexOf(u8, fresh, "○ idle") != null);
}

test "a run that produced nothing is never dressed as a completion" {
    var ui = UiState{};

    // A probe's synthesized terminator: phase 2, all measurements zero.
    var buf: [128]u8 = undefined;
    const synthesized = try chipFor(&buf, .{
        .have_report = true,
        .phase = engine_mod.phase_done,
        .decode_tok_s = 0,
    }, &ui);
    try std.testing.expect(std.mem.indexOf(u8, synthesized, "✗ no result") != null);
    try std.testing.expect(std.mem.indexOf(u8, synthesized, "complete") == null);

    // A host-local engine killed mid-decode, with a partial rate.
    var buf2: [128]u8 = undefined;
    const killed = try chipFor(&buf2, .{
        .have_report = true,
        .phase = engine_mod.phase_decode,
        .decode_tok_s = 30.0,
        .failed = true,
    }, &ui);
    try std.testing.expect(std.mem.indexOf(u8, killed, "✗ no result") != null);
    try std.testing.expect(std.mem.indexOf(u8, killed, "decoding") == null);
}

test "the clock shows the run's own elapsed time, not the probe's" {
    var ui = UiState{};
    var engine = engine_mod.Engine{ .name = "zzz", .tok_s = 59.44 };
    engine.progress = .{ .have_report = true, .phase = engine_mod.phase_done, .elapsed_ns = 41_600_000_000 };

    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeClock(&w, engine, &ui);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "41.6 s") != null);

    var buf2: [128]u8 = undefined;
    var w2: std.Io.Writer = .fixed(&buf2);
    try writeClock(&w2, .{ .name = "zzz", .tok_s = 0 }, &ui);
    try std.testing.expect(std.mem.indexOf(u8, w2.buffered(), "monitoring") != null);
}

test "identity is coloured the same in every run state" {
    var hello = proto.Hello{};
    const dev = "Pixel 8";
    @memcpy(hello.device_name[0..dev.len], dev);
    const soc = "Tensor G3";
    @memcpy(hello.soc_name[0..soc.len], soc);

    const states = [_]engine_mod.Progress{
        .{},
        .{ .have_report = true, .phase = engine_mod.phase_prefill },
        .{ .have_report = true, .phase = engine_mod.phase_decode },
        .{ .have_report = true, .phase = engine_mod.phase_done, .elapsed_ns = 1_200_000_000 },
    };

    for (states) |progress| {
        var ui = UiState{};
        var engine = engine_mod.Engine{ .name = "zzz", .tok_s = 32.9, .model = "Neutrino-0.6B" };
        engine.progress = progress;

        var buf: [4096]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
        try render(&canvas, &hello, engine, .{ .policy = .{} }, &ui, 120);
        const text = out.buffered();

        inline for (theme.logo) |colour| {
            try std.testing.expect(std.mem.indexOf(u8, text, colour ++ "z") != null);
        }
        try std.testing.expect(std.mem.indexOf(u8, text, theme.accent ++ "bench") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, theme.accent ++ "Neutrino-0.6B") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, theme.sub ++ "Pixel 8") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, theme.sub ++ "Tensor G3") != null);
    }
}

test "the status stays at the right edge whatever the names beside it" {
    const Names = struct { device: []const u8 = "", soc: []const u8 = "", model: []const u8 = "" };
    const run: engine_mod.Progress = .{ .have_report = true, .phase = engine_mod.phase_decode, .elapsed_ns = 41_600_000_000 };
    var row_buf: [4096]u8 = undefined;
    for ([_]Names{
        .{},
        .{ .device = "Pixel 8 Pro", .soc = "Tensor G3", .model = "DeepSeek-R1-Distill-Qwen-1.5B" },
        .{ .device = "小米手机小米手机", .soc = "骁龙", .model = "模型" ** 40 },
        .{ .device = "\x1b[31mphone", .model = "x" ** 255 },
    }) |names| {
        var hello: proto.Hello = .{};
        @memcpy(hello.device_name[0..names.device.len], names.device);
        @memcpy(hello.soc_name[0..names.soc.len], names.soc);
        const engine: engine_mod.Engine = .{ .name = "zzz", .tok_s = 12, .model = names.model, .progress = run };
        for (theme.limits.min_cols - 1 - 2 * theme.margin..theme.limits.max_cols - 2 * theme.margin + 1) |content_w| {
            const edge = theme.margin + content_w;
            for ([_]bool{ false, true }) |lost| {
                var ui: UiState = .{};
                if (lost) ui.setStatus("probe disconnected");
                var out: std.Io.Writer = .fixed(&row_buf);
                var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
                try render(&canvas, &hello, engine, .{ .policy = .{} }, &ui, content_w);
                const row = std.mem.trimEnd(u8, out.buffered(), "\n");
                errdefer std.debug.print("{d} cells: {s}\n", .{ content_w, row });
                try std.testing.expect(std.mem.indexOf(u8, row, if (lost) "○ reconnecting" else "● decoding") != null);
                try std.testing.expect(std.mem.indexOf(u8, row, "bench") != null);
                try std.testing.expectEqual(edge, tui.cell.width(row));
            }
            for ([_]ModelAgreement{ .unknown, .same, .differ }, [_][]const u8{ "", "same model", "models differ" }) |agreement, expected| {
                var out: std.Io.Writer = .fixed(&row_buf);
                var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
                try renderRace(&canvas, 5, 1, names.model, agreement, content_w);
                const row = std.mem.trimEnd(u8, out.buffered(), "\n");
                errdefer std.debug.print("{d} cells: {s}\n", .{ content_w, row });
                try std.testing.expect(std.mem.indexOf(u8, row, expected) != null);
                try std.testing.expect(std.mem.indexOf(u8, row, "(1 shown)") != null);
                try std.testing.expectEqual(edge, tui.cell.width(row));
            }
        }
    }
}

test "a name is cut only once the clock is gone" {
    var hello: proto.Hello = .{};
    @memcpy(hello.device_name[0.."phone".len], "phone");
    const engine: engine_mod.Engine = .{ .name = "zzz", .tok_s = 12, .model = "x" ** 40, .progress = .{
        .have_report = true,
        .phase = engine_mod.phase_decode,
        .elapsed_ns = 41_600_000_000,
    } };
    // The gutter, a space, ` · phone`, ` / ` and the model, then a blank, the
    // chip, three spaces and the clock.
    const names_w = 1 + "zzzbench".len + " / phone".len + " / ".len + 40;
    const chip_w = 1 + "@ decoding".len;
    const clock_w = "   41.6 s".len;
    const Case = struct { content_w: usize, names: bool, clock: bool };
    for ([_]Case{
        .{ .content_w = names_w + chip_w + clock_w, .names = true, .clock = true },
        .{ .content_w = names_w + chip_w + clock_w - 1, .names = true, .clock = false },
        .{ .content_w = names_w + chip_w, .names = true, .clock = false },
        .{ .content_w = names_w + chip_w - 1, .names = false, .clock = false },
    }) |case| {
        var ui: UiState = .{};
        var buf: [1024]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
        try render(&canvas, &hello, engine, null, &ui, case.content_w);
        try std.testing.expectEqual(case.names, std.mem.indexOf(u8, out.buffered(), "x" ** 40) != null);
        try std.testing.expectEqual(case.clock, std.mem.indexOf(u8, out.buffered(), "41.6 s") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "● decoding") != null);
    }
}

test "the wordmark still measures eight cells" {
    // The chip is right-aligned against this width, which must not count the
    // colours.
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeWordmark(&w);
    try std.testing.expectEqual(@as(usize, "zzzbench".len), tui.cell.width(w.buffered()));
}

test "the wordmark colours each z, and the rest in the accent" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeWordmark(&w);
    inline for (theme.logo) |colour| {
        try std.testing.expect(std.mem.indexOf(u8, w.buffered(), colour) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), theme.accent ++ "bench") != null);
}
